import Foundation
import WebKit

/// Extension-like ad removal beyond WKContentRuleList domain rules:
/// cosmetic filtering (AdGuard `##selector` rules injected as CSS),
/// in-stream video ad handling, JSON ad-field pruning, and a subset of
/// AdGuard scriptlets (`#%#//scriptlet(...)`, the syntax the AdGuard
/// lists actually ship; `#$#//scriptlet(...)` and uBO `##+js(...)` are
/// also accepted). This is deliberately a
/// subset of what a full ad-blocking extension does — see README.
enum AdScripts {

    // MARK: - Parsed filter model

    struct ScriptletCall: Equatable {
        var name: String
        var args: [String]
    }

    struct Parsed {
        var genericSelectors: [String] = []
        /// domain -> selectors (host or any parent domain matches)
        var domainSelectors: [String: [String]] = [:]
        /// domain -> selectors excepted via `#@#`
        var exceptions: [String: Set<String>] = [:]
        var genericExceptions: Set<String> = []
        var domainScriptlets: [String: [ScriptletCall]] = [:]
        /// First-seen order, for deterministic document-start caps.
        var domainSelectorOrder: [String] = []
        var domainScriptletOrder: [String] = []
        var genericScriptlets: [ScriptletCall] = []
        var unsupportedScriptlets: Set<String> = []
        /// Extended-CSS rules (`selector:has-text(text)` / `:contains(text)`)
        /// that plain CSS cannot express; matched by a JS DOM scan.
        /// Stored as [baseSelector, textPattern].
        var genericExtended: [[String]] = []
        var domainExtended: [String: [[String]]] = [:]
        var domainExtendedOrder: [String] = []
    }

    // Caps keep injected payloads and per-page CSS work bounded even when the
    // user updates from a full AdGuard list (tens of thousands of rules).
    static let maxGenericSelectors = 4_000
    static let maxDomainSelectorsTotal = 60_000
    static let maxSelectorsPerPage = 3_500
    static let maxScriptletsPerPage = 512
    static let maxExtendedPerPage = 250
    /// Embedded domain-selector payload cap. The full 60k parse cap would
    /// mean a multi-MB script compiled in every frame of every page
    /// (the old 24k budget was ~600 KB of JS parsed per frame — a major
    /// browsing-lag source); rules are embedded video-site-first, then
    /// first-seen (bundled/mobile/base lists first), up to this budget,
    /// and the JS side applies at most `maxSelectorsPerPage` on any one
    /// page. Host rules beyond the budget still apply via the
    /// post-commit `hostScript(forHost:)` safety net, which is
    /// host-relevant only.
    static let maxEmbeddedDomainSelectors = 8_000

    static let supportedScriptlets: Set<String> = [
        "abort-on-property-read",
        "abort-on-property-write",
        "set-constant",
        "prevent-setTimeout",
        "prevent-setInterval",
        "remove-attr",
        "remove-class",
        "json-prune",
        "json-prune-fetch-response",
        "json-prune-xhr-response",
        "trusted-replace-fetch-response",
        "trusted-replace-xhr-response",
        "remove-node-text",
        "abort-current-inline-script",
        "set-cookie",
        "set-local-storage-item",
        "set-session-storage-item",
        "noeval",
        "prevent-window-open",
        "adjust-setTimeout",
        "adjust-setInterval",
    ]

    /// uBO/AdGuard alias names normalized to the canonical implementation.
    static let scriptletAliases: [String: String] = [
        "set": "set-constant",
        "aopr": "abort-on-property-read",
        "aopw": "abort-on-property-write",
        "acis": "abort-current-inline-script",
    ]

    private static var cachedParsed: Parsed?
    private static var cachedSignature: String?
    private static var cachedScripts: [Bool: String] = [:]
    private static var cachedScriptSignature: String?
    /// Guards the caches above: parsing/script-building now happen on
    /// background queues (prewarm, filter install), reads on main.
    private static let cacheLock = NSLock()

    static func invalidateCache() {
        cacheLock.lock()
        cachedParsed = nil
        cachedSignature = nil
        cachedScripts = [:]
        cachedScriptSignature = nil
        cacheLock.unlock()
    }

    /// Parse the filter text and build both document-start scripts off
    /// the main thread, so first page load / opening Settings never
    /// pays for it synchronously.
    static func prewarm() {
        Task.detached(priority: .utility) {
            _ = parsed()
            _ = documentStartScript(cosmetic: true)
            _ = documentStartScript(cosmetic: false)
        }
    }

    /// Counts if the parse cache is already warm; nil when cold, so
    /// diagnostics UI never forces a synchronous multi-MB parse.
    static func cachedCounts() -> (cosmetic: Int, scriptlet: Int)? {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        guard let cachedParsed,
              cachedSignature == AdBlock.currentTextSignature()
        else { return nil }
        return counts(of: cachedParsed)
    }

    /// Parsed cosmetic/scriptlet rules from the current filter text
    /// (updated list if cached, otherwise bundled), merged with the curated
    /// site rules below so they survive a filter update.
    static func parsed() -> Parsed {
        // Stable signature computed once per filter-text version by
        // AdBlock; the old `text.hashValue` re-hashed megabytes on
        // every call (every web-view apply, every diagnostics refresh).
        let signature = AdBlock.currentTextSignature()
        cacheLock.lock()
        if let cachedParsed, cachedSignature == signature {
            cacheLock.unlock()
            return cachedParsed
        }
        cacheLock.unlock()
        var result = parse(AdBlock.currentFilterText())
        mergeCurated(into: &result)
        cacheLock.lock()
        cachedParsed = result
        cachedSignature = signature
        cacheLock.unlock()
        AdBlock.recordDiagnostics(cosmetic: counts(of: result).cosmetic,
                                  scriptlet: counts(of: result).scriptlet)
        if !result.unsupportedScriptlets.isEmpty {
            NSLog("[Skylark] Unsupported scriptlets ignored: %@",
                  result.unsupportedScriptlets.sorted().joined(separator: ", "))
        }
        return result
    }

    // MARK: - Parsing

    static func parse(_ text: String) -> Parsed {
        var parsed = Parsed()
        var domainSelectorCount = 0
        var domainExtendedCount = 0
        // O(1) dedup sets. The old `array.contains` checks made parsing
        // quadratic in the generic-selector count (thousands of linear
        // scans over up to 4,000 entries, on the main thread).
        var genericSeen = Set<String>()
        var domainSelectorSeen = Set<String>()
        var genericExtendedSeen = Set<String>()
        var domainExtendedSeen = Set<String>()

        func addScriptlet(_ call: ScriptletCall, domains: [String]) {
            if domains.isEmpty {
                if parsed.genericScriptlets.count < maxScriptletsPerPage {
                    parsed.genericScriptlets.append(call)
                }
            } else {
                for domain in domains {
                    if parsed.domainScriptlets[domain] == nil {
                        parsed.domainScriptletOrder.append(domain)
                    }
                    parsed.domainScriptlets[domain, default: []].append(call)
                }
            }
        }

        for rawLine in text.split(separator: "\n") {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("!") || line.hasPrefix("[") { continue }

            // Exception scriptlets are not applied; check first because
            // they also contain the scriptlet markers below.
            // AdGuard: #@%#//scriptlet(...), legacy #@$#//scriptlet(...);
            // uBO: #@#+js(...).
            if line.contains("#@%#//scriptlet(")
                || line.contains("#@$#//scriptlet(")
                || line.contains("#@#+js(") { continue }

            // AdGuard scriptlet rule — the syntax the fetched AdGuard
            // lists (filters.adtidy.org) actually use:
            //   [domains]#%#//scriptlet('name', 'arg', ...)
            // The legacy `#$#//scriptlet(...)` spelling is accepted too.
            // (This parser previously only knew `#$#` and then discarded
            // every `#%#` line, so the scriptlet count on device was 0
            // and no json-prune/set-constant rule ever ran.)
            if let range = line.range(of: "#%#//scriptlet(")
                ?? line.range(of: "#$#//scriptlet(") {
                let domainsPart = String(line[..<range.lowerBound])
                let callPart = String(line[range.upperBound...])
                guard let rawCall = parseScriptletCall(callPart) else { continue }
                let call = ScriptletCall(
                    name: scriptletAliases[rawCall.name] ?? rawCall.name,
                    args: rawCall.args)
                guard supportedScriptlets.contains(call.name) else {
                    parsed.unsupportedScriptlets.insert(rawCall.name)
                    continue
                }
                guard let domains = parseDomainList(domainsPart) else { continue }
                addScriptlet(call, domains: domains)
                continue
            }
            // uBO scriptlet rule: [domains]##+js(name, arg, ...)
            if let range = line.range(of: "##+js(") {
                let domainsPart = String(line[..<range.lowerBound])
                var callPart = String(line[range.upperBound...])
                if callPart.hasSuffix(")") { callPart = String(callPart.dropLast()) }
                let fields = splitScriptletArgs(callPart)
                guard let rawName = fields.first, !rawName.isEmpty else { continue }
                let name = scriptletAliases[rawName] ?? rawName
                guard supportedScriptlets.contains(name) else {
                    parsed.unsupportedScriptlets.insert(rawName)
                    continue
                }
                guard let domains = parseDomainList(domainsPart) else { continue }
                addScriptlet(ScriptletCall(name: name,
                                           args: Array(fields.dropFirst())),
                             domains: domains)
                continue
            }
            // Remaining #%# rules are arbitrary-JS injection and #$#
            // rules are CSS injection; neither is executed here.
            if line.contains("#%#") || line.contains("#$#") { continue }

            // Cosmetic exception: [domains]#@#selector
            if let range = line.range(of: "#@#") {
                let domainsPart = String(line[..<range.lowerBound])
                let selector = String(line[range.upperBound...])
                guard isPlainSelector(selector),
                      let domains = parseDomainList(domainsPart) else { continue }
                if domains.isEmpty {
                    parsed.genericExceptions.insert(selector)
                } else {
                    for domain in domains {
                        parsed.exceptions[domain, default: []].insert(selector)
                    }
                }
                continue
            }

            // Cosmetic rule: [domains]##selector
            if let range = line.range(of: "##") {
                let domainsPart = String(line[..<range.lowerBound])
                let selector = String(line[range.upperBound...])
                guard let domains = parseDomainList(domainsPart) else { continue }
                if let extended = parseExtendedSelector(selector) {
                    let key = extended.joined(separator: "\u{1}")
                    if domains.isEmpty {
                        if parsed.genericExtended.count < maxExtendedPerPage,
                           genericExtendedSeen.insert(key).inserted {
                            parsed.genericExtended.append(extended)
                        }
                    } else if domainExtendedCount < 20_000 {
                        for domain in domains
                        where domainExtendedSeen.insert(domain + "\u{1}" + key).inserted {
                            if parsed.domainExtended[domain] == nil {
                                parsed.domainExtendedOrder.append(domain)
                            }
                            parsed.domainExtended[domain, default: []].append(extended)
                            domainExtendedCount += 1
                        }
                    }
                    continue
                }
                guard isPlainSelector(selector) else { continue }
                if domains.isEmpty {
                    if parsed.genericSelectors.count < maxGenericSelectors,
                       genericSeen.insert(selector).inserted {
                        parsed.genericSelectors.append(selector)
                    }
                } else if domainSelectorCount < maxDomainSelectorsTotal {
                    for domain in domains
                    where domainSelectorSeen.insert(domain + "\u{1}" + selector).inserted {
                        if parsed.domainSelectors[domain] == nil {
                            parsed.domainSelectorOrder.append(domain)
                        }
                        parsed.domainSelectors[domain, default: []].append(selector)
                        domainSelectorCount += 1
                    }
                }
                continue
            }
            // Network rules are handled by AdBlock.parseDomains.
        }
        return parsed
    }

    /// "example.com,~music.example.com" -> ["example.com"]
    /// (negated entries are dropped; the rule still applies to the
    /// positive domains). "" -> [] (generic rule). Returns nil when a
    /// domain part was present but yielded no usable positive domain
    /// (negated-only or wildcard-only lists): the old code treated
    /// those as generic, applying e.g. `~example.com#%#//scriptlet(…)`
    /// on every site. `*.example.com` normalizes to `example.com`.
    private static func parseDomainList(_ part: String) -> [String]? {
        let trimmed = part.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty { return [] }
        let domains: [String] = trimmed.split(separator: ",").compactMap { raw in
            var domain = raw.trimmingCharacters(in: .whitespaces).lowercased()
            if domain.hasPrefix("*.") { domain = String(domain.dropFirst(2)) }
            guard !domain.isEmpty, !domain.hasPrefix("~"), domain != "*",
                  domain.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "." || $0 == "-" })
            else { return nil }
            return domain
        }
        return domains.isEmpty ? nil : domains
    }

    /// Only plain CSS selectors are injected. Extended-CSS pseudo-classes
    /// (:has-text, :contains, :xpath, :style, :remove, :-abp-…) need an
    /// engine WebKit does not provide here, so those rules are skipped.
    private static func isPlainSelector(_ selector: String) -> Bool {
        guard !selector.isEmpty, selector.count <= 512 else { return false }
        let lowered = selector.lowercased()
        // :has()/:not()/:is()/:where() are native in modern WebKit and
        // stay. Only non-standard extended-CSS markers are rejected here
        // (:has-text/:contains are handled by parseExtendedSelector).
        for marker in [":has-text", ":contains", ":xpath", ":style(", ":remove(",
                       ":-abp-", ":matches-css", ":matches-attr", ":upward",
                       "{", "}", "<", ">", ";"] {
            // Note: ">" is the child combinator in plain CSS; only reject it
            // when it looks like markup. Handled below.
            if marker == ">" { continue }
            if lowered.contains(marker) { return false }
        }
        if selector.contains("<") { return false }
        return true
    }

    /// Split uBO `##+js(...)` arguments on commas that are not inside
    /// quotes or a /regex/ literal. Args are unquoted in uBO syntax;
    /// surrounding quotes are stripped when present.
    private static func splitScriptletArgs(_ part: String) -> [String] {
        var fields: [String] = []
        var current = ""
        var quote: Character?
        var inRegex = false
        var escaped = false
        for ch in part {
            if escaped { current.append(ch); escaped = false; continue }
            if ch == "\\" { current.append(ch); escaped = true; continue }
            if let q = quote {
                current.append(ch)
                if ch == q { quote = nil }
                continue
            }
            switch ch {
            case "'", "\"":
                quote = ch; current.append(ch)
            case "/":
                // A slash starting a field (after comma/space) opens a
                // regex literal; commas inside it are not separators.
                let trimmed = current.trimmingCharacters(in: .whitespaces)
                if trimmed.isEmpty { inRegex = true }
                else if inRegex { inRegex = false }
                current.append(ch)
            case "," where !inRegex:
                fields.append(current.trimmingCharacters(in: .whitespaces))
                current = ""
            default:
                current.append(ch)
            }
        }
        fields.append(current.trimmingCharacters(in: .whitespaces))
        return fields.map { field in
            var value = field
            if value.count >= 2,
               (value.hasPrefix("'") && value.hasSuffix("'"))
                || (value.hasPrefix("\"") && value.hasSuffix("\"")) {
                value = String(value.dropFirst().dropLast())
            }
            return value
        }
    }

    /// Parse an extended-CSS selector of the common form
    /// `base:has-text(text)` or `base:contains(text)` (also
    /// `:-abp-contains`). Returns [baseSelector, text] or nil when the
    /// selector is not (only) that form — other extended markers
    /// (:upward, :style, chained pseudos…) stay unsupported.
    private static func parseExtendedSelector(_ selector: String) -> [String]? {
        guard selector.count <= 512 else { return nil }
        for marker in [":has-text(", ":contains(", ":-abp-contains("] {
            guard let range = selector.range(of: marker, options: .caseInsensitive)
            else { continue }
            let base = String(selector[..<range.lowerBound])
                .trimmingCharacters(in: .whitespaces)
            // Text runs to the matching close paren at end of selector.
            var rest = String(selector[range.upperBound...])
            guard rest.hasSuffix(")") else { return nil }
            rest = String(rest.dropLast())
            // Reject chained extended pseudos after the text argument.
            let restLower = rest.lowercased()
            if restLower.contains(":has-text(") || restLower.contains(":contains(")
                || restLower.contains(":upward") || restLower.contains(":style(") {
                return nil
            }
            var text = rest.trimmingCharacters(in: .whitespaces)
            if text.count >= 2,
               (text.hasPrefix("\"") && text.hasSuffix("\""))
                || (text.hasPrefix("'") && text.hasSuffix("'")) {
                text = String(text.dropFirst().dropLast())
            }
            guard !text.isEmpty else { return nil }
            let baseSelector = base.isEmpty ? "div" : base
            // Base must itself be plain CSS (native :has/:not allowed).
            guard isPlainSelector(baseSelector) else { return nil }
            return [baseSelector, text]
        }
        return nil
    }

    static func counts(of rules: Parsed) -> (cosmetic: Int, scriptlet: Int) {
        let cosmetic = rules.genericSelectors.count
            + rules.domainSelectors.values.reduce(0) { $0 + $1.count }
            + rules.genericExtended.count
            + rules.domainExtended.values.reduce(0) { $0 + $1.count }
        let scriptlet = rules.genericScriptlets.count
            + rules.domainScriptlets.values.reduce(0) { $0 + $1.count }
        return (cosmetic, scriptlet)
    }

    /// Rule counts for the settings diagnostics UI.
    static func counts() -> (cosmetic: Int, scriptlet: Int) {
        counts(of: parsed())
    }

    /// Parse `'name', 'arg1', 'arg2')` (the part after `//scriptlet(`).
    /// Empty-string arguments are preserved (trusted-replace rules use
    /// `''` as the replacement; dropping it shifted every later arg),
    /// quoted whitespace is kept, and backslash escapes only unescape
    /// the quote/backslash itself so regex args keep their `\[`, `\.`
    /// etc. intact.
    private static func parseScriptletCall(_ part: String) -> ScriptletCall? {
        var args: [String] = []
        var current = ""
        var currentQuoted = false
        var quote: Character?
        var escaped = false
        func finishArg() {
            args.append(currentQuoted
                ? current
                : current.trimmingCharacters(in: .whitespaces))
            current = ""
            currentQuoted = false
        }
        for ch in part {
            if escaped {
                if ch == quote || ch == "\\" {
                    current.append(ch)
                } else {
                    current.append("\\")
                    current.append(ch)
                }
                escaped = false
                continue
            }
            if ch == "\\", quote != nil {
                escaped = true
                continue
            }
            if let q = quote {
                if ch == q { quote = nil } else { current.append(ch) }
                continue
            }
            switch ch {
            case "'", "\"":
                if current.trimmingCharacters(in: .whitespaces).isEmpty {
                    current = ""
                }
                currentQuoted = true
                quote = ch
            case ",":
                finishArg()
            case ")":
                finishArg()
                guard let name = args.first, !name.isEmpty else { return nil }
                return ScriptletCall(name: name, args: Array(args.dropFirst()))
            default:
                current.append(ch)
            }
        }
        return nil
    }

    // MARK: - Curated site rules (always applied, survive filter updates)

    private static func mergeCurated(into parsed: inout Parsed) {
        // Curated video-site scriptlets, so json-prune / set-constant
        // run on the main video host even when the fetched list only
        // targets its music/kids/no-cookie hosts (AdGuard's list does
        // exactly that) or before any filter update. Deduped against
        // list-provided calls for the same domain.
        for domain in curatedScriptletDomains {
            for call in curatedScriptlets
            where !(parsed.domainScriptlets[domain]?.contains(call) ?? false) {
                if parsed.domainScriptlets[domain] == nil {
                    parsed.domainScriptletOrder.append(domain)
                }
                parsed.domainScriptlets[domain, default: []].append(call)
            }
        }
        for (domains, selectors) in curatedCosmetics {
            for domain in domains {
                for selector in selectors
                where !(parsed.domainSelectors[domain]?.contains(selector) ?? false) {
                    parsed.domainSelectors[domain, default: []].append(selector)
                }
            }
        }
    }

    /// Hand-curated cosmetic selectors for sites where domain blocking alone
    /// leaves promoted/sponsored slots visible. Selectors target ad
    /// containers only; if a site renames them the rule simply stops
    /// matching (no breakage).
    /// Host of the large video site whose in-stream ads the generic
    /// video rules target, assembled from parts.
    static let videoSiteHost = ["you", "tube"].joined() + ".com"

    static var curatedScriptletDomains: [String] {
        [videoSiteHost, "www." + videoSiteHost, "m." + videoSiteHost,
         "music." + videoSiteHost,
         videoSiteHost.replacingOccurrences(of: ".com", with: "-nocookie.com"),
         "www." + videoSiteHost.replacingOccurrences(of: ".com",
                                                     with: "-nocookie.com")]
    }

    static let curatedScriptlets: [ScriptletCall] = [
        ScriptletCall(name: "json-prune", args: [
            "playerResponse.adPlacements playerResponse.playerAds "
                + "playerResponse.adSlots adPlacements playerAds adSlots"]),
        ScriptletCall(name: "set-constant",
                      args: ["ytInitialPlayerResponse.adPlacements", "undefined"]),
        ScriptletCall(name: "set-constant",
                      args: ["ytInitialPlayerResponse.playerAds", "undefined"]),
        ScriptletCall(name: "set-constant",
                      args: ["ytInitialPlayerResponse.adSlots", "undefined"]),
    ]

    static let curatedCosmetics: [([String], [String])] = [
        ([videoSiteHost, "m." + videoSiteHost, "music." + videoSiteHost], [
            "ytd-ad-slot-renderer",
            "ytd-display-ad-renderer",
            "ytd-promoted-sparkles-web-renderer",
            "ytd-promoted-video-renderer",
            "ytd-in-feed-ad-layout-renderer",
            "ytd-banner-promo-renderer",
            "ytd-statement-banner-renderer",
            "#masthead-ad",
            "#player-ads",
            ".ytp-ad-overlay-container",
            ".ytp-ad-overlay-slot",
            ".ytp-ad-text-overlay",
            ".ytp-ad-image-overlay",
            "ytm-promoted-sparkles-web-renderer",
            "ytm-companion-ad-renderer",
            ".ad-container",
            "ytd-companion-slot-renderer",
            "ytd-action-companion-ad-renderer",
        ]),
        (["x.com", "twitter.com"], [
            // Promoted tweets carry no stable class; this matches the
            // promoted label container used by the web client.
            "[data-testid=\"placementTracking\"]",
        ]),
        (["reddit.com", "old.reddit.com"], [
            "shreddit-ad-post",
            ".promotedlink",
            ".premium-banner-outer",
            "#ad_main",
            ".ad-container",
        ]),
        (["facebook.com", "m.facebook.com"], [
            // Sponsored posts are heavily obfuscated; only stable ad
            // containers are targeted. Expect partial coverage.
            "[data-pagelet=\"RightRail\"] .sponsored_ad",
            "div[data-ad-preview]",
        ]),
        (["twitch.tv"], [
            // Twitch ads are server-side inserted (SSAI) into the stream;
            // only page chrome around them can be hidden. See README.
            ".stream-display-ad__container",
            "[data-a-target=\"video-ad-label\"]",
            ".tw-advertisement",
        ]),
        (["instagram.com"], [
            "article:has(a[href*=\"/ads/\"])", // skipped by isPlainSelector path; kept for documentation
        ].filter { isPlainSelector($0) }),
    ]

    // MARK: - Script generation

    private static func jsonArray(_ strings: [String]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: strings),
              let json = String(data: data, encoding: .utf8) else { return "[]" }
        return json
    }

    private static func jsonString(_ string: String) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: [string]),
              let json = String(data: data, encoding: .utf8) else { return "\"\"" }
        return String(json.dropFirst().dropLast())
    }

    private static func jsonObject(_ dict: [String: [String]]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: dict),
              let json = String(data: data, encoding: .utf8) else { return "{}" }
        return json
    }

    /// Document-start script, injected in every frame before page scripts:
    /// generic + host-matched cosmetic CSS, generic + host-matched
    /// scriptlets, JSON ad-field pruning, and in-stream video ad handling.
    /// Host rules are embedded (capped, first-seen order) and matched in
    /// JS, because injecting them at navigation commit is too late for
    /// scriptlets and lets ad elements paint first.
    static func documentStartScript(cosmetic: Bool) -> String {
        // Built once per filter-text version and cached: rebuilding
        // JSON-serialized thousands of selectors on the main thread
        // for every tab creation and every settings-toggle refresh.
        let signature = AdBlock.currentTextSignature()
        cacheLock.lock()
        if cachedScriptSignature == signature,
           let cached = cachedScripts[cosmetic] {
            cacheLock.unlock()
            return cached
        }
        cacheLock.unlock()
        let script = buildDocumentStartScript(cosmetic: cosmetic)
        cacheLock.lock()
        if cachedScriptSignature != signature {
            cachedScripts = [:]
            cachedScriptSignature = signature
        }
        cachedScripts[cosmetic] = script
        cacheLock.unlock()
        return script
    }

    private static func buildDocumentStartScript(cosmetic: Bool) -> String {
        let rules = parsed()
        var parts: [String] = [scriptletLibrary, extendedMatcherJS, jsonPruneScript, videoSiteScript]

        // Host scriptlets (prioritize the video site, then first-seen).
        var scriptletMap: [String: [[Any]]] = [:]
        var scriptletBudget = maxScriptletsPerPage
        let scriptletDomains = prioritized(rules.domainScriptletOrder)
        for domain in scriptletDomains {
            guard scriptletBudget > 0, let calls = rules.domainScriptlets[domain] else { break }
            let taken = Array(calls.prefix(scriptletBudget))
            scriptletBudget -= taken.count
            scriptletMap[domain] = taken.map { [$0.name, $0.args] as [Any] }
        }
        if !rules.genericScriptlets.isEmpty || !scriptletMap.isEmpty {
            let generic: [[Any]] = rules.genericScriptlets.map { [$0.name, $0.args] as [Any] }
            parts.append("""
            (function() {
              var host = location.hostname.toLowerCase();
              var generic = \(jsonValue(generic));
              var byDomain = \(jsonValue(scriptletMap));
              var budget = \(maxScriptletsPerPage);
              generic.forEach(function(c) {
                if (budget-- > 0) window.__skylarkScriptlets.run(c[0], c[1]);
              });
              Object.keys(byDomain).forEach(function(domain) {
                if (host === domain || host.endsWith('.' + domain)) {
                  byDomain[domain].forEach(function(c) {
                    if (budget-- > 0) window.__skylarkScriptlets.run(c[0], c[1]);
                  });
                }
              });
            })();
            """)
        }

        if cosmetic {
            let generic = rules.genericSelectors.filter {
                !rules.genericExceptions.contains($0)
            }
            var domainMap: [String: [String]] = [:]
            var budget = maxEmbeddedDomainSelectors
            for domain in prioritized(rules.domainSelectorOrder) {
                guard budget > 0, let selectors = rules.domainSelectors[domain] else { break }
                let taken = Array(selectors.prefix(budget))
                budget -= taken.count
                domainMap[domain] = taken
            }
            // Curated rules always included, even past the budget.
            for (domains, selectors) in curatedCosmetics {
                for domain in domains {
                    var merged = domainMap[domain] ?? []
                    for selector in selectors where !merged.contains(selector) {
                        merged.append(selector)
                    }
                    domainMap[domain] = merged
                }
            }
            var exceptionMap: [String: [String]] = [:]
            for (domain, selectors) in rules.exceptions {
                exceptionMap[domain] = Array(selectors)
            }
            parts.append("""
            (function() {
              var generic = \(jsonArray(generic));
              var byDomain = \(jsonObject(domainMap));
              var exceptions = \(jsonObject(exceptionMap));
              var host = location.hostname.toLowerCase();
              // Host rules first so they survive the per-page cap.
              var selectors = [];
              var excepted = {};
              Object.keys(byDomain).forEach(function(domain) {
                if (host === domain || host.endsWith('.' + domain)) {
                  selectors = selectors.concat(byDomain[domain]);
                }
              });
              selectors = selectors.concat(generic);
              Object.keys(exceptions).forEach(function(domain) {
                if (host === domain || host.endsWith('.' + domain)) {
                  exceptions[domain].forEach(function(sel) { excepted[sel] = true; });
                }
              });
              selectors = selectors.filter(function(sel) { return !excepted[sel]; });
              selectors = Array.from(new Set(selectors)).slice(0, \(maxSelectorsPerPage));
              if (!selectors.length) return;
              window.__skylarkCosmetic = window.__skylarkCosmetic || [];
              window.__skylarkCosmetic = window.__skylarkCosmetic.concat(selectors);
              \(cssInjectorJS)
            })();
            """)

            // Extended-CSS (:has-text/:contains) via JS DOM scan.
            var extendedMap: [String: [[String]]] = [:]
            var extendedBudget = maxExtendedPerPage
            for domain in prioritized(rules.domainExtendedOrder) {
                guard extendedBudget > 0,
                      let entries = rules.domainExtended[domain] else { break }
                let taken = Array(entries.prefix(extendedBudget))
                extendedBudget -= taken.count
                extendedMap[domain] = taken
            }
            if !rules.genericExtended.isEmpty || !extendedMap.isEmpty {
                parts.append("""
                (function() {
                  var host = location.hostname.toLowerCase();
                  var rules = \(jsonValue(rules.genericExtended));
                  var byDomain = \(jsonValue(extendedMap));
                  Object.keys(byDomain).forEach(function(domain) {
                    if (host === domain || host.endsWith('.' + domain)) {
                      rules = byDomain[domain].concat(rules);
                    }
                  });
                  rules = rules.slice(0, \(maxExtendedPerPage));
                  if (rules.length && window.__skylarkExtended) {
                    window.__skylarkExtended.apply(rules);
                  }
                })();
                """)
            }
        }
        return parts.joined(separator: "\n")
    }

    /// Video-site domains first, then the rest in first-seen order.
    private static func prioritized(_ domains: [String]) -> [String] {
        let curated = Set(curatedScriptletDomains)
        let first = domains.filter {
            curated.contains($0) || $0 == videoSiteHost
                || $0.hasSuffix("." + videoSiteHost)
        }
        let firstSet = Set(first)
        return first + domains.filter { !firstSet.contains($0) }
    }

    private static func jsonValue(_ value: Any) -> String {
        guard JSONSerialization.isValidJSONObject(value),
              let data = try? JSONSerialization.data(withJSONObject: value),
              let json = String(data: data, encoding: .utf8) else { return "null" }
        return json
    }

    /// Host cosmetic CSS re-applied after navigation commit as a safety net
    /// (document-start injection is primary; scriptlets are not re-run).
    static func hostScript(forHost host: String) -> String? {
        let rules = parsed()
        let lowered = host.lowercased()
        var selectors: [String] = []
        var excepted = Set<String>()
        var candidate = lowered
        while true {
            if let found = rules.domainSelectors[candidate] {
                selectors.append(contentsOf: found)
            }
            if let found = rules.exceptions[candidate] {
                excepted.formUnion(found)
            }
            guard let dot = candidate.firstIndex(of: ".") else { break }
            candidate = String(candidate[candidate.index(after: dot)...])
            if !candidate.contains(".") { break }
        }
        selectors = Array(Set(selectors)).filter { !excepted.contains($0) }
        if selectors.count > maxSelectorsPerPage {
            selectors = Array(selectors.prefix(maxSelectorsPerPage))
        }
        var extended: [[String]] = []
        candidate = lowered
        while true {
            if let found = rules.domainExtended[candidate] {
                extended.append(contentsOf: found)
            }
            guard let dot = candidate.firstIndex(of: ".") else { break }
            candidate = String(candidate[candidate.index(after: dot)...])
            if !candidate.contains(".") { break }
        }
        extended = Array(extended.prefix(maxExtendedPerPage))
        guard !selectors.isEmpty || !extended.isEmpty else { return nil }
        return """
        (function() {
          window.__skylarkCosmetic = window.__skylarkCosmetic || [];
          window.__skylarkCosmetic = window.__skylarkCosmetic.concat(\(jsonArray(selectors)));
          \(cssInjectorJS)
          if (window.__skylarkExtended) {
            window.__skylarkExtended.apply(\(jsonValue(extended)));
          }
        })();
        """
    }

    /// Extended-CSS matcher for `base:has-text(text)` / `:contains(text)`
    /// rules: scans matching elements, hides those whose text matches
    /// (literal substring, or /regex/flags), and re-scans on DOM mutation
    /// (throttled). Hiding (not removing) keeps layout scripts from
    /// erroring on missing nodes.
    private static let extendedMatcherJS = #"""
    (function() {
      if (window.__skylarkExtended) return;
      var rules = [];
      var scheduled = false;
      function textMatches(pattern, text) {
        if (!pattern) return false;
        var m = pattern.match(/^\/(.+)\/([a-z]*)$/);
        if (m) {
          try { return new RegExp(m[1], m[2]).test(text); } catch (e) { return false; }
        }
        return text.indexOf(pattern) !== -1;
      }
      function scan() {
        scheduled = false;
        if (!rules.length || !document.documentElement) return;
        rules.forEach(function(rule) {
          var base = rule[0], pattern = rule[1];
          var nodes;
          try { nodes = document.querySelectorAll(base); } catch (e) { return; }
          var limit = Math.min(nodes.length, 2000);
          for (var i = 0; i < limit; i++) {
            var el = nodes[i];
            if (el.__skylarkHidden) continue;
            var text = el.textContent || '';
            if (text.length > 4000) text = text.slice(0, 4000);
            if (textMatches(pattern, text)) {
              el.__skylarkHidden = true;
              try { el.style.setProperty('display', 'none', 'important'); } catch (e) {}
            }
          }
        });
      }
      function schedule() {
        if (scheduled) return;
        scheduled = true;
        setTimeout(scan, 400);
      }
      window.__skylarkExtended = {
        apply: function(newRules) {
          (newRules || []).forEach(function(rule) {
            var key = rule[0] + '\u0001' + rule[1];
            var exists = rules.some(function(r) {
              return (r[0] + '\u0001' + r[1]) === key;
            });
            if (!exists && rules.length < 500) rules.push(rule);
          });
          scan();
          if (!window.__skylarkExtendedWatching && document.documentElement) {
            window.__skylarkExtendedWatching = true;
            try {
              new MutationObserver(schedule).observe(document.documentElement, {
                childList: true, subtree: true
              });
            } catch (e) {}
            if (document.readyState === 'loading') {
              document.addEventListener('DOMContentLoaded', schedule, { once: true });
            }
          }
        }
      };
    })();
    """#

    /// (Re)builds the cosmetic <style> element from accumulated selectors.
    /// Idempotent; safe to run at document start (attaches to <html>) and
    /// again after commit.
    private static let cssInjectorJS = #"""
      var apply = function() {
        var list = window.__skylarkCosmetic || [];
        if (!list.length) return;
        var el = document.getElementById('skylark-cosmetic');
        if (!el) {
          el = document.createElement('style');
          el.id = 'skylark-cosmetic';
          (document.head || document.documentElement).appendChild(el);
        }
        el.textContent = Array.from(new Set(list)).join(',\n') + ' { display: none !important; }';
      };
      apply();
      if (document.readyState === 'loading') {
        document.addEventListener('DOMContentLoaded', apply, { once: true });
      }
    """#

    private static func scriptletCallsJS(_ calls: [ScriptletCall]) -> String {
        let invocations = calls.map { call -> String in
            let argsJSON = jsonArray(call.args)
            return "window.__skylarkScriptlets.run(\(jsonString(call.name)), \(argsJSON));"
        }
        return "(function() {\n" + invocations.joined(separator: "\n") + "\n})();"
    }

    // MARK: - Scriptlet library (safe subset)

    /// Implementations of the supported AdGuard scriptlets. Anything outside
    /// the subset is ignored at parse time and logged. Each implementation
    /// is defensive: failures are swallowed so a bad rule cannot break the
    /// page.
    private static let scriptletLibrary = #"""
    (function() {
      if (window.__skylarkScriptlets) return;
      function chainParent(chain) {
        var parts = String(chain).split('.');
        var obj = window;
        for (var i = 0; i < parts.length - 1; i++) {
          if (obj == null) return null;
          obj = obj[parts[i]];
        }
        return { obj: obj, prop: parts[parts.length - 1] };
      }
      function parseValue(raw) {
        if (raw === 'true') return true;
        if (raw === 'false') return false;
        if (raw === 'undefined') return undefined;
        if (raw === 'null') return null;
        if (raw === 'noopFunc') return function() {};
        if (raw === 'trueFunc') return function() { return true; };
        if (raw === 'falseFunc') return function() { return false; };
        var num = Number(raw);
        if (raw !== '' && raw !== undefined && !isNaN(num)) return num;
        return raw;
      }
      function matchesPattern(pattern, text) {
        if (!pattern) return true;
        try {
          var m = String(pattern).match(/^\/(.+)\/([a-z]*)$/);
          if (m) return new RegExp(m[1], m[2]).test(text || '');
        } catch (e) {}
        return (text || '').indexOf(pattern) !== -1;
      }

      // ---- Ad-field pruning: raw-text rewrite first, object prune second ----
      // Renaming the keys in the raw JSON text means the page's own parser
      // never produces ad fields at all, whichever code path it uses
      // (JSON.parse, Response.json/text, XHR, TextDecoder + JSON.parse).
      // Object pruning then covers payloads that arrive as live objects
      // (inline globals, responseType 'json').
      var pruneKeys = ['adPlacements', 'adPlacement', 'playerAds', 'adSlots',
        'adBreakParams', 'adBreakHeartbeatParams', 'playerAdParams',
        'enforcementMessageViewModel', 'adServingData',
        'instreamAdBreakParams', 'adInterruptions'];
      var prunePaths = [];
      var fetchReplacements = [];
      var xhrReplacements = [];

      function textMayContainAds(text) {
        if (typeof text !== 'string' || text.length < 12) return false;
        for (var i = 0; i < pruneKeys.length; i++) {
          if (text.indexOf(pruneKeys[i]) !== -1) return true;
        }
        return false;
      }
      function rewriteRaw(text) {
        var out = text;
        for (var i = 0; i < pruneKeys.length; i++) {
          var key = pruneKeys[i];
          if (out.indexOf(key) === -1) continue;
          out = out.split('"' + key + '":').join('"' + key + '_":');
          out = out.split('"' + key + '" :').join('"' + key + '_" :');
          // Escaped form inside a JSON string that gets parsed again later.
          out = out.split('\\"' + key + '\\":').join('\\"' + key + '_\\":');
        }
        return out;
      }
      function applyReplacements(text, url, list) {
        var out = text;
        list.forEach(function(rule) {
          if (!matchesPattern(rule.urlPattern, url || '')) return;
          try {
            var m = String(rule.pattern).match(/^\/(.+)\/([a-z]*)$/);
            if (m) {
              var flags = m[2].indexOf('g') === -1 ? m[2] + 'g' : m[2];
              out = out.replace(new RegExp(m[1], flags), rule.replacement);
            } else if (rule.pattern) {
              out = out.split(rule.pattern).join(rule.replacement);
            }
          } catch (e) {}
        });
        return out;
      }
      // Full raw-text pipeline. Returns the original string when nothing
      // matched, so callers can avoid reconstructing responses needlessly.
      function processText(text, url, kind) {
        if (typeof text !== 'string' || !text) return text;
        var list = kind === 'xhr' ? xhrReplacements : fetchReplacements;
        var out = text;
        if (list.length) out = applyReplacements(out, url, list);
        if (textMayContainAds(out)) out = rewriteRaw(out);
        if (prunePaths.length) {
          var head = prunePaths.some(function(path) {
            return out.indexOf(path.split('.')[0]) !== -1;
          });
          if (head) {
            try {
              var parsed = origJSONParse(out);
              pruneObject(parsed);
              out = JSON.stringify(parsed);
            } catch (e) {}
          }
        }
        return out;
      }

      // Swallow later writes of ad fields onto a player-response object:
      // the player sometimes merges a fresh response into the existing one.
      function trapAdKeys(node) {
        ['adPlacements', 'playerAds', 'adSlots'].forEach(function(key) {
          try {
            var desc = Object.getOwnPropertyDescriptor(node, key);
            if (desc && desc.configurable === false) return;
            Object.defineProperty(node, key, {
              configurable: true, enumerable: false,
              get: function() { return []; },
              set: function() {}
            });
          } catch (e) {}
        });
      }
      function pruneObject(root) {
        if (!root || typeof root !== 'object') return root;
        var seen = (typeof WeakSet !== 'undefined') ? new WeakSet() : null;
        var budget = 60000;
        (function walk(node, depth) {
          if (!node || typeof node !== 'object' || depth > 20 || budget-- <= 0) return;
          if (seen) { if (seen.has(node)) return; seen.add(node); }
          if (Array.isArray(node)) {
            for (var i = 0; i < node.length; i++) walk(node[i], depth + 1);
            return;
          }
          var hadAds = false;
          pruneKeys.forEach(function(k) {
            if (k in node) { hadAds = true; try { delete node[k]; } catch (e) {} }
            if ((k + '_') in node) { try { delete node[k + '_']; } catch (e) {} }
          });
          var playerLike = ('videoDetails' in node) ||
            ('playabilityStatus' in node) || ('streamingData' in node);
          if (hadAds || playerLike) trapAdKeys(node);
          Object.keys(node).forEach(function(k) { walk(node[k], depth + 1); });
        })(root, 0);
        prunePaths.forEach(function(path) {
          var parts = path.split('.');
          (function del(node, i) {
            if (!node || typeof node !== 'object') return;
            if (i === parts.length - 1) {
              if (parts[i] === '*') Object.keys(node).forEach(function(k) { delete node[k]; });
              else delete node[parts[i]];
              return;
            }
            if (parts[i] === '*') Object.keys(node).forEach(function(k) { del(node[k], i + 1); });
            else del(node[parts[i]], i + 1);
          })(root, 0);
        });
        return root;
      }

      var origJSONParse = JSON.parse;
      var pruneInstalled = false;
      var processedResponses = (typeof WeakSet !== 'undefined') ? new WeakSet() : null;

      function pruneNestedPlayerConfig(value) {
        try {
          var args = value && value.config && value.config.args;
          if (!args) return;
          ['raw_player_response', 'raw_watch_next_response'].forEach(function(key) {
            var raw = args[key];
            if (typeof raw === 'string' && textMayContainAds(raw)) {
              args[key] = rewriteRaw(raw);
            } else if (raw && typeof raw === 'object') {
              pruneObject(raw);
            }
          });
        } catch (e) {}
      }

      function installPrune() {
        if (pruneInstalled) return;
        pruneInstalled = true;

        // JSON.parse: rewrite raw text before the page's parser sees it.
        try {
          JSON.parse = function(text, reviver) {
            if (typeof text === 'string' &&
                (textMayContainAds(text) || prunePaths.length)) {
              var rewritten = processText(text, '', 'fetch');
              var result = origJSONParse.call(JSON, rewritten, reviver);
              try { pruneObject(result); } catch (e) {}
              return result;
            }
            return origJSONParse.apply(JSON, arguments);
          };
        } catch (e) {}

        // Response.text/json: catches any fetch the fetch hook did not
        // inspect (unknown content type, Request objects, etc.).
        try {
          if (window.Response && Response.prototype.text) {
            var origText = Response.prototype.text;
            Response.prototype.text = function() {
              var self = this;
              return origText.apply(this, arguments).then(function(text) {
                try {
                  if (processedResponses && processedResponses.has(self)) return text;
                  return processText(text, self.url || '', 'fetch');
                } catch (e) { return text; }
              });
            };
            Response.prototype.json = function() {
              var self = this;
              return origText.call(this).then(function(text) {
                var processed = text;
                try {
                  if (!(processedResponses && processedResponses.has(self))) {
                    processed = processText(text, self.url || '', 'fetch');
                  }
                } catch (e) {}
                var value = origJSONParse(processed);
                try { pruneObject(value); } catch (e) {}
                return value;
              });
            };
          }
        } catch (e) {}

        // fetch: inspect player/next-style API and JSON responses, rewrite
        // the raw body, and hand back a reconstructed Response preserving
        // status, statusText and headers (minus length/encoding).
        try {
          if (window.fetch) {
            var origFetch = window.fetch;
            window.fetch = function(input, init) {
              var requestURL = '';
              try {
                requestURL = (typeof input === 'string') ? input
                  : (input && input.url) || String(input);
              } catch (e) {}
              return origFetch.apply(window, arguments).then(function(response) {
                try {
                  var url = response.url || requestURL;
                  var type = '';
                  var length = 0;
                  try {
                    type = (response.headers.get('content-type') || '').toLowerCase();
                    length = parseInt(response.headers.get('content-length') || '0', 10);
                  } catch (e) {}
                  var apiLike = /\/(player|next|browse|search|guide|reel_watch|get_watch)(\?|\/|$)/.test(url) ||
                    url.indexOf('/v1/') !== -1;
                  var jsonLike = type.indexOf('json') !== -1 ||
                    type.indexOf('text/plain') !== -1 || type === '';
                  var binary = /^(image|video|audio|font)\//.test(type) ||
                    type.indexOf('event-stream') !== -1 ||
                    type.indexOf('octet-stream') !== -1 ||
                    type.indexOf('protobuf') !== -1;
                  if (binary || length > 25000000) return response;
                  if (!apiLike && !jsonLike && !fetchReplacements.length) return response;
                  if (response.status === 204 || response.status === 304) return response;
                  return response.clone().text().then(function(text) {
                    var processed = processText(text, url, 'fetch');
                    if (processed === text) return response;
                    try {
                      var headers = new Headers(response.headers);
                      headers.delete('content-length');
                      headers.delete('content-encoding');
                      var rebuilt = new Response(processed, {
                        status: response.status,
                        statusText: response.statusText,
                        headers: headers
                      });
                      try {
                        Object.defineProperty(rebuilt, 'url', { value: url });
                        Object.defineProperty(rebuilt, 'redirected',
                          { value: response.redirected });
                      } catch (e) {}
                      if (processedResponses) processedResponses.add(rebuilt);
                      return rebuilt;
                    } catch (e) { return response; }
                  }, function() { return response; });
                } catch (e) { return response; }
              });
            };
          }
        } catch (e) {}

        // XHR: rewrite responseText raw, prune responseType 'json' objects.
        try {
          var proto = window.XMLHttpRequest && XMLHttpRequest.prototype;
          if (proto) {
            var origOpen = proto.open;
            proto.open = function(method, url) {
              try { this.__skylarkURL = String(url); } catch (e) {}
              return origOpen.apply(this, arguments);
            };
            var textDesc = Object.getOwnPropertyDescriptor(proto, 'responseText');
            var respDesc = Object.getOwnPropertyDescriptor(proto, 'response');
            var cache = (typeof WeakMap !== 'undefined') ? new WeakMap() : null;
            if (textDesc && textDesc.get && textDesc.configurable) {
              Object.defineProperty(proto, 'responseText', {
                configurable: true, enumerable: textDesc.enumerable,
                get: function() {
                  var raw = textDesc.get.call(this);
                  try {
                    if (this.readyState === 4 &&
                        (!this.responseType || this.responseType === 'text') &&
                        typeof raw === 'string') {
                      if (cache && cache.has(this)) return cache.get(this);
                      var out = processText(raw, this.__skylarkURL || '', 'xhr');
                      if (cache) cache.set(this, out);
                      return out;
                    }
                  } catch (e) {}
                  return raw;
                }
              });
            }
            if (respDesc && respDesc.get && respDesc.configurable) {
              Object.defineProperty(proto, 'response', {
                configurable: true, enumerable: respDesc.enumerable,
                get: function() {
                  var raw = respDesc.get.call(this);
                  try {
                    if (this.readyState === 4 && this.responseType === 'json') {
                      pruneObject(raw);
                    } else if (this.readyState === 4 &&
                               (!this.responseType || this.responseType === 'text') &&
                               typeof raw === 'string') {
                      return processText(raw, this.__skylarkURL || '', 'xhr');
                    }
                  } catch (e) {}
                  return raw;
                }
              });
            }
          }
        } catch (e) {}

        // Player-data globals: prune/rename on assignment. Inline scripts
        // assign object literals directly (no JSON.parse involved), so this
        // trap — in the page world — is what covers first load.
        var globalNames = ['ytInitialPlayerResponse', 'ytInitialData',
          'ytplayer', 'ytInitialGuideData'];
        globalNames.forEach(function(name) {
          try {
            var current = window[name];
            if (current && typeof current === 'object') {
              pruneObject(current);
              pruneNestedPlayerConfig(current);
            }
            var desc = Object.getOwnPropertyDescriptor(window, name);
            if (desc && desc.configurable === false) return;
            Object.defineProperty(window, name, {
              configurable: true, enumerable: true,
              get: function() { return current; },
              set: function(v) {
                try {
                  if (v && typeof v === 'object') {
                    pruneObject(v);
                    pruneNestedPlayerConfig(v);
                  }
                } catch (e) {}
                current = v;
              }
            });
          } catch (e) {}
        });
        // Safety net for the first seconds: if the page redefines a global
        // or merges ad fields into the existing object after assignment,
        // prune again. Cheap and time-boxed.
        var polls = 0;
        var poller = setInterval(function() {
          polls++;
          if (polls > 40) { clearInterval(poller); return; }
          globalNames.forEach(function(name) {
            try {
              var value = window[name];
              if (value && typeof value === 'object') {
                pruneObject(value);
                pruneNestedPlayerConfig(value);
              }
            } catch (e) {}
          });
        }, 400);
      }

      window.__skylarkPrune = {
        install: installPrune,
        prune: pruneObject,
        rewrite: rewriteRaw,
        addPaths: function(args) {
          (args || []).forEach(function(arg) {
            String(arg).split(/\s+/).forEach(function(path) {
              // Fetch/xhr variants may carry a URL pattern argument; it is
              // not a JSON path. Paths never contain '/'.
              if (path && path.indexOf('/') === -1) prunePaths.push(path);
            });
          });
          installPrune();
        },
        addReplacement: function(kind, pattern, replacement, urlPattern) {
          var rule = {
            pattern: pattern || '',
            replacement: replacement === undefined ? '' : replacement,
            urlPattern: urlPattern || ''
          };
          if (kind === 'xhr') xhrReplacements.push(rule);
          else fetchReplacements.push(rule);
          installPrune();
        }
      };

      function setConstant(chain, raw) {
        var parts = String(chain).split('.');
        var value = parseValue(raw);
        (function define(obj, i) {
          if (!obj || (typeof obj !== 'object' && typeof obj !== 'function')) return;
          var prop = parts[i];
          if (i === parts.length - 1) {
            try {
              Object.defineProperty(obj, prop, {
                configurable: true, writable: false, value: value
              });
            } catch (e) { try { obj[prop] = value; } catch (e2) {} }
            return;
          }
          var child = obj[prop];
          if (!child || typeof child !== 'object') child = {};
          define(child, i + 1);
          try {
            Object.defineProperty(obj, prop, {
              configurable: true, enumerable: true,
              get: function() { return child; },
              set: function(v) {
                child = (v && typeof v === 'object') ? v : {};
                define(child, i + 1);
              }
            });
          } catch (e) { try { obj[prop] = child; } catch (e2) {} }
        })(window, 0);
      }

      var impl = {
        'abort-on-property-read': function(chain) {
          var t = chainParent(chain); if (!t || t.obj == null) return;
          var value;
          try {
            Object.defineProperty(t.obj, t.prop, {
              configurable: true,
              get: function() { throw new ReferenceError(chain); },
              set: function(v) { value = v; }
            });
          } catch (e) {}
        },
        'abort-on-property-write': function(chain) {
          var t = chainParent(chain); if (!t || t.obj == null) return;
          var value;
          try {
            Object.defineProperty(t.obj, t.prop, {
              configurable: true,
              get: function() { return value; },
              set: function() { throw new ReferenceError(chain); }
            });
          } catch (e) {}
        },
        'set-constant': setConstant,
        'set': setConstant,
        'prevent-setTimeout': function(pattern, delay) {
          var orig = window.setTimeout;
          window.setTimeout = function(fn, ms) {
            var src = typeof fn === 'function' ? String(fn) : String(fn);
            if (matchesPattern(pattern, src) &&
                (delay === undefined || delay === '' || String(ms) === String(delay))) {
              return 0;
            }
            return orig.apply(window, arguments);
          };
        },
        'prevent-setInterval': function(pattern, delay) {
          var orig = window.setInterval;
          window.setInterval = function(fn, ms) {
            var src = typeof fn === 'function' ? String(fn) : String(fn);
            if (matchesPattern(pattern, src) &&
                (delay === undefined || delay === '' || String(ms) === String(delay))) {
              return 0;
            }
            return orig.apply(window, arguments);
          };
        },
        'remove-attr': function(attr, selector) {
          var run = function() {
            try {
              document.querySelectorAll(selector || '*').forEach(function(el) {
                el.removeAttribute(attr);
              });
            } catch (e) {}
          };
          run();
          var pending = false;
          new MutationObserver(function() {
            if (pending) return;
            pending = true;
            setTimeout(function() { pending = false; run(); }, 500);
          }).observe(document.documentElement, { childList: true, subtree: true, attributes: true });
        },
        'remove-class': function(cls, selector) {
          var run = function() {
            try {
              document.querySelectorAll(selector || '*').forEach(function(el) {
                el.classList.remove(cls);
              });
            } catch (e) {}
          };
          run();
          var pending = false;
          new MutationObserver(function() {
            if (pending) return;
            pending = true;
            setTimeout(function() { pending = false; run(); }, 500);
          }).observe(document.documentElement, { childList: true, subtree: true, attributes: true });
        },
        'remove-node-text': function(selector, pattern) {
          var sel = selector || 'script';
          var run = function() {
            try {
              document.querySelectorAll(sel).forEach(function(el) {
                if (matchesPattern(pattern, el.textContent || '')) el.remove();
              });
            } catch (e) {}
          };
          run();
          var pending = false;
          try {
            new MutationObserver(function() {
              if (pending) return;
              pending = true;
              setTimeout(function() { pending = false; run(); }, 500);
            }).observe(document.documentElement, { childList: true, subtree: true });
          } catch (e) {}
        },
        'json-prune': function() {
          window.__skylarkPrune.addPaths(Array.prototype.slice.call(arguments));
        },
        'json-prune-fetch-response': function() {
          window.__skylarkPrune.addPaths(Array.prototype.slice.call(arguments));
        },
        'json-prune-xhr-response': function() {
          window.__skylarkPrune.addPaths(Array.prototype.slice.call(arguments));
        },
        'trusted-replace-fetch-response': function(pattern, replacement, urlPattern) {
          window.__skylarkPrune.addReplacement('fetch', pattern, replacement, urlPattern);
        },
        'trusted-replace-xhr-response': function(pattern, replacement, urlPattern) {
          window.__skylarkPrune.addReplacement('xhr', pattern, replacement, urlPattern);
        },
        'abort-current-inline-script': function(chain, pattern) {
          var t = chainParent(chain); if (!t || t.obj == null) return;
          var value;
          try {
            Object.defineProperty(t.obj, t.prop, {
              configurable: true,
              get: function() {
                var stack = '';
                try { throw new Error(); } catch (e) { stack = e.stack || ''; }
                if (!pattern || matchesPattern(pattern, stack)) {
                  throw new ReferenceError(chain);
                }
                return value;
              },
              set: function(v) { value = v; }
            });
          } catch (e) {}
        },
        'set-cookie': function(name, rawValue, path) {
          if (!name) return;
          var value = parseValue(rawValue);
          if (value === undefined || value === null) value = '';
          if (typeof value === 'object' || typeof value === 'function') value = '';
          try {
            document.cookie = name + '=' + encodeURIComponent(String(value)) +
              '; path=' + (path || '/') + '; max-age=31536000; SameSite=Lax';
          } catch (e) {}
        },
        'set-local-storage-item': function(name, rawValue) {
          try {
            var value = parseValue(rawValue);
            localStorage.setItem(name, value === undefined ? '' : String(value));
          } catch (e) {}
        },
        'set-session-storage-item': function(name, rawValue) {
          try {
            var value = parseValue(rawValue);
            sessionStorage.setItem(name, value === undefined ? '' : String(value));
          } catch (e) {}
        },
        'noeval': function() {
          try {
            window.eval = function() { throw new EvalError('eval blocked'); };
          } catch (e) {}
        },
        'prevent-window-open': function(pattern) {
          var orig = window.open;
          window.open = function(url) {
            if (!pattern || matchesPattern(pattern, String(url || ''))) return null;
            return orig.apply(window, arguments);
          };
        },
        'adjust-setTimeout': function(pattern, delay) {
          var orig = window.setTimeout;
          window.setTimeout = function(fn, ms) {
            var src = typeof fn === 'function' ? String(fn) : String(fn);
            if (matchesPattern(pattern, src)) {
              return orig.call(window, fn, Number(delay) || 0);
            }
            return orig.apply(window, arguments);
          };
        },
        'adjust-setInterval': function(pattern, delay) {
          var orig = window.setInterval;
          window.setInterval = function(fn, ms) {
            var src = typeof fn === 'function' ? String(fn) : String(fn);
            if (matchesPattern(pattern, src)) {
              return orig.call(window, fn, Number(delay) || 0);
            }
            return orig.apply(window, arguments);
          };
        }
      };
      window.__skylarkScriptlets = {
        run: function(name, args) {
          try {
            var fn = impl[name];
            if (fn) { fn.apply(null, args || []); }
            else if (window.console) { console.debug('[Skylark] unsupported scriptlet', name); }
          } catch (e) {}
        }
      };
    })();
    """#

    // MARK: - JSON pruning + in-stream video ad handling

    /// Installs JSON ad-field pruning (parse / fetch / XHR / player-data
    /// globals) in every frame at document start.
    private static let jsonPruneScript = """
    (function() {
      try { window.__skylarkPrune.install(); } catch (e) {}
    })();
    """

    /// Document-start handler for the large video site. Skippable ads are
    /// skipped; unskippable ads are muted, sped up and seeked to the end
    /// where the player allows it; overlays/companions/feed ad slots are
    /// hidden or removed. Playback state is restored when the ad ends.
    /// Fallback layer behind JSON pruning; server-side insertion makes
    /// this an arms race — see README.
    private static var videoSiteScript: String {
        videoSiteScriptTemplate.replacingOccurrences(
            of: "__VIDEO_HOST__", with: videoSiteHost)
    }

    private static let videoSiteScriptTemplate = #"""
    (function() {
      var host = location.hostname.toLowerCase();
      if (!(host === '__VIDEO_HOST__' || host.endsWith('.__VIDEO_HOST__'))) return;
      if (window.__skylarkVideoSite) return;
      window.__skylarkVideoSite = true;

      var adActive = false;
      var savedMuted = false;
      var savedRate = 1;
      var seekedSrc = '';

      function player() {
        return document.querySelector('#movie_player') ||
               document.querySelector('.html5-video-player');
      }
      function isAdShowing() {
        var p = player();
        if (p && p.classList.contains('ad-showing')) return true;
        return !!document.querySelector('.ytp-ad-player-overlay, .ytp-ad-skip-button, .ytp-skip-ad-button');
      }
      function clickSkip() {
        var btn = document.querySelector(
          '.ytp-skip-ad-button, .ytp-ad-skip-button, .ytp-ad-skip-button-modern, button.ytp-ad-skip-button');
        if (btn) { btn.click(); return true; }
        return false;
      }
      function cleanSlots() {
        document.querySelectorAll(
          'ytd-ad-slot-renderer, ytd-display-ad-renderer, ytd-in-feed-ad-layout-renderer, ' +
          'ytm-companion-ad-renderer, ytd-companion-slot-renderer'
        ).forEach(function(el) { el.remove(); });
      }
      function tick() {
        try {
          cleanSlots();
          var video = document.querySelector('video.html5-main-video') ||
                      document.querySelector('#movie_player video');
          var ad = isAdShowing();
          if (ad && video) {
            if (!adActive) {
              adActive = true;
              savedMuted = video.muted;
              savedRate = video.playbackRate || 1;
              seekedSrc = '';
            }
            if (clickSkip()) return;
            // Unskippable: mute + fast-forward. Guard against touching the
            // main video: only while the player reports an ad.
            video.muted = true;
            if (video.playbackRate < 16) {
              try { video.playbackRate = 16; } catch (e) {}
            }
            var src = video.currentSrc || '';
            if (isFinite(video.duration) && video.duration > 0 &&
                video.currentTime < video.duration - 0.15 &&
                seekedSrc !== src + ':' + video.duration) {
              seekedSrc = src + ':' + video.duration;
              try { video.currentTime = Math.max(0, video.duration - 0.05); } catch (e) {}
            }
          } else if (adActive) {
            adActive = false;
            if (video) {
              video.muted = savedMuted;
              try { video.playbackRate = savedRate; } catch (e) {}
            }
          }
        } catch (e) {}
      }

      var pending = false;
      function schedule() {
        if (pending) return;
        pending = true;
        setTimeout(function() { pending = false; tick(); }, 200);
      }
      function start() {
        tick();
        new MutationObserver(schedule).observe(document.documentElement, {
          childList: true, subtree: true,
          attributes: true, attributeFilter: ['class']
        });
        // Fallback poll: player state changes do not always mutate the DOM.
        setInterval(tick, 700);
      }
      if (document.readyState === 'loading') {
        document.addEventListener('DOMContentLoaded', start, { once: true });
      } else {
        start();
      }
    })();
    """#
}
