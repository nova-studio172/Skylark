import Foundation
import WebKit

/// Converts AdGuard/EasyList-style domain rules into a WKContentRuleList.
/// Cosmetic (`##selector`) and scriptlet (`#$#//scriptlet(...)`) rules are
/// handled separately by AdScripts, since WKContentRuleList cannot express
/// them.
enum AdBlock {
    static let maxRules = 50_000
    /// The default subscription. Updating from this URL fetches and merges
    /// the base and mobile lists; a custom URL is fetched as-is.
    static let defaultFilterURL =
        "https://filters.adtidy.org/extension/chromium/filters/2.txt"
    private static let mobileFilterURL =
        "https://filters.adtidy.org/extension/chromium/filters/11.txt"
    private static let updatedAtKey = "cachedFilterUpdatedAt"
    private static var cachedList: WKContentRuleList?
    private static var cachedSignature: String?
    private static var compileTask: Task<WKContentRuleList?, Never>?
    private static var compileSignature: String?

    static func bundledFilterText() -> String {
        guard let url = Bundle.main.url(forResource: "filters", withExtension: "txt"),
              let text = try? String(contentsOf: url, encoding: .utf8) else { return "" }
        return text
    }

    /// Filter text currently in effect (updated list or bundled subset).
    static func currentFilterText() -> String {
        UserDefaults.standard.string(forKey: "cachedFilterText") ?? bundledFilterText()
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

    /// Parse domain rules that can be expressed as whole-domain blocks.
    /// Rules restricted to a path, a site (`$domain=`), or first-party
    /// context are skipped rather than over-blocking the whole domain;
    /// `@@||domain^` exceptions remove a domain and its subdomains.
    static func parseDomains(_ text: String) -> [String] {
        var domains: [String] = []
        var seen = Set<String>()
        var exceptions = Set<String>()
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
            if line.hasPrefix("||") {
                line = String(line.dropFirst(2))
            } else if line.hasPrefix("|") || line.hasPrefix("/") || line.hasPrefix("*") {
                continue
            } else {
                // Hosts-file style: "0.0.0.0 ads.example.com"
                let fields = line.split(separator: " ")
                if fields.count == 2, fields[0] == "0.0.0.0" || fields[0] == "127.0.0.1" {
                    line = String(fields[1])
                }
            }
            // Split off $options; skip rules whose options restrict scope
            // in ways a whole-domain block cannot honor.
            var options = ""
            if let dollar = line.firstIndex(of: "$") {
                options = String(line[line.index(after: dollar)...]).lowercased()
                line = String(line[..<dollar])
                if options.contains("domain=") || options.contains("~third-party")
                    || options.contains("first-party") || options.contains("badfilter")
                    || options.contains("document") || options.contains("elemhide")
                    || options.contains("generichide") || options.contains("genericblock") {
                    continue
                }
            }
            // A path-specific rule (||domain/path) is not a domain block.
            if let slash = line.firstIndex(of: "/") {
                let after = line[line.index(after: slash)...]
                if !after.isEmpty { continue }
                line = String(line[..<slash])
            }
            if let cut = line.firstIndex(where: { "^*".contains($0) }) {
                line = String(line[..<cut])
            }
            let domain = line.lowercased()
            guard domain.contains("."), !domain.contains(" "),
                  domain.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "." || $0 == "-" }),
                  !domain.hasPrefix("."), !domain.hasSuffix(".") else { continue }
            if isException {
                exceptions.insert(domain)
                continue
            }
            guard !seen.contains(domain) else { continue }
            seen.insert(domain)
            domains.append(domain)
        }
        if !exceptions.isEmpty {
            domains.removeAll { domain in
                exceptions.contains(domain)
                    || exceptions.contains { domain.hasSuffix("." + $0) }
            }
        }
        if domains.count > maxRules {
            domains = Array(domains.prefix(maxRules))
        }
        return domains
    }

    static func ruleListJSON(domains: [String]) -> String {
        // Batch domains into shared rules: 50k single-domain rules compile
        // slowly and can fail; if-domain is an OR list, so batches of 250
        // keep the same semantics in ~200 rules.
        var rules: [[String: Any]] = []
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
        guard let data = try? JSONSerialization.data(withJSONObject: rules),
              let json = String(data: data, encoding: .utf8) else { return "[]" }
        return json
    }

    /// The already-compiled list for the current rules, if available.
    /// Lets web views attach rules synchronously before first navigation.
    @MainActor
    static func readyRuleList() -> WKContentRuleList? {
        cachedSignature == signature(for: currentFilterText()) ? cachedList : nil
    }

    /// Compiled rule list for the current filter text. Concurrent callers
    /// share one compile; failures are logged and not cached, so a later
    /// call retries instead of serving nil forever.
    @MainActor
    static func compiledRuleList() async -> WKContentRuleList? {
        let text = currentFilterText()
        let sig = signature(for: text)
        if let cachedList, cachedSignature == sig { return cachedList }
        if let compileTask, compileSignature == sig { return await compileTask.value }
        let task = Task { @MainActor () -> WKContentRuleList? in
            let domains = parseDomains(text)
            guard !domains.isEmpty else { return nil }
            let json = ruleListJSON(domains: domains)
            // Versioned identifier: recompiling under one fixed identifier
            // can hand back the previous rules; a signature-scoped name
            // always matches the current text.
            let identifier = "skylark-adblock-\(sig)"
            let (list, error): (WKContentRuleList?, Error?) =
                await withCheckedContinuation { continuation in
                    WKContentRuleListStore.default().compileContentRuleList(
                        forIdentifier: identifier,
                        encodedContentRuleList: json
                    ) { list, error in
                        continuation.resume(returning: (list, error))
                    }
                }
            if let list {
                NSLog("[Skylark] Content rule list compiled: %d domain rules", domains.count)
                cachedList = list
                cachedSignature = sig
            } else {
                NSLog("[Skylark] Content rule list compile failed (%d domains): %@",
                      domains.count, String(describing: error))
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

    /// Warm the compiled list at launch so the first page is covered.
    @MainActor
    static func prewarm() {
        Task { @MainActor in _ = await compiledRuleList() }
    }

    /// Fetch filter list(s), cache merged with the bundled subset (so
    /// curated rules survive), and return the domain-rule count. The
    /// default URL merges base + mobile; a custom URL is fetched alone.
    @MainActor
    static func updateFilters(from urlString: String) async throws -> Int {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        let urls: [String]
        if trimmed.isEmpty || trimmed == defaultFilterURL {
            // Mobile first so its domains win the 50k cap prioritization.
            urls = [mobileFilterURL, defaultFilterURL]
        } else {
            urls = [trimmed]
        }
        var texts: [String] = []
        for candidate in urls {
            guard let url = URL(string: candidate) else {
                throw NSError(domain: "Skylark", code: 1,
                              userInfo: [NSLocalizedDescriptionKey: String(localized: "Invalid filter URL")])
            }
            let (data, response) = try await URLSession.shared.data(from: url)
            if let http = response as? HTTPURLResponse, http.statusCode >= 400 {
                throw NSError(domain: "Skylark", code: 4,
                              userInfo: [NSLocalizedDescriptionKey:
                                            String(localized: "Filter update failed") + " (HTTP \(http.statusCode))"])
            }
            guard let text = String(data: data, encoding: .utf8) else {
                throw NSError(domain: "Skylark", code: 2,
                              userInfo: [NSLocalizedDescriptionKey: String(localized: "Filter list is not valid text")])
            }
            texts.append(text)
        }
        let merged = ([bundledFilterText()] + texts).joined(separator: "\n")
        let domains = parseDomains(merged)
        guard !domains.isEmpty else {
            throw NSError(domain: "Skylark", code: 3,
                          userInfo: [NSLocalizedDescriptionKey: String(localized: "No usable rules in filter list")])
        }
        UserDefaults.standard.set(merged, forKey: "cachedFilterText")
        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: updatedAtKey)
        cachedList = nil
        cachedSignature = nil
        AdScripts.invalidateCache()
        _ = await compiledRuleList()
        return domains.count
    }

    /// Auto-update on launch when rules were never updated or are stale
    /// (> 3 days). Returns true when new rules were installed.
    @MainActor
    static func updateIfStale(from urlString: String) async -> Bool {
        let last = UserDefaults.standard.double(forKey: updatedAtKey)
        let age = Date().timeIntervalSince1970 - last
        guard last == 0 || age > 3 * 24 * 60 * 60 else { return false }
        do {
            _ = try await updateFilters(from: urlString)
            return true
        } catch {
            NSLog("[Skylark] Filter auto-update failed: %@", String(describing: error))
            return false
        }
    }

    static func resetToBundled() {
        UserDefaults.standard.removeObject(forKey: "cachedFilterText")
        UserDefaults.standard.removeObject(forKey: updatedAtKey)
        cachedList = nil
        cachedSignature = nil
        AdScripts.invalidateCache()
    }
}
