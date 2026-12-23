import Foundation
import WebKit

/// Extension-like ad removal beyond WKContentRuleList domain rules:
/// cosmetic filtering (AdGuard `##selector` rules injected as CSS),
/// in-stream video ad handling, JSON ad-field pruning, and a subset of
/// AdGuard scriptlets (`#$#//scriptlet(...)`). This is deliberately a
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
    }

    // Caps keep injected payloads and per-page CSS work bounded even when the
    // user updates from a full AdGuard list (tens of thousands of rules).
    static let maxGenericSelectors = 2_000
    static let maxDomainSelectorsTotal = 20_000
    static let maxSelectorsPerPage = 4_000
    static let maxScriptletsPerPage = 64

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
    ]

    private static var cachedParsed: Parsed?
    private static var cachedSignature: String?

    static func invalidateCache() {
        cachedParsed = nil
        cachedSignature = nil
    }

    /// Parsed cosmetic/scriptlet rules from the current filter text
    /// (updated list if cached, otherwise bundled), merged with the curated
    /// site rules below so they survive a filter update.
    static func parsed() -> Parsed {
        let text = AdBlock.currentFilterText()
        let signature = "\(text.count)-\(text.hashValue)"
        if let cachedParsed, cachedSignature == signature { return cachedParsed }
        var result = parse(text)
        mergeCurated(into: &result)
        cachedParsed = result
        cachedSignature = signature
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
        for rawLine in text.split(separator: "\n") {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("!") || line.hasPrefix("[") { continue }

            // Exception scriptlets (#@$#) are not applied; check first because
            // they also contain the "#$#//scriptlet(" marker.
            if line.contains("#@$#") { continue }
            // Scriptlet rule: [domains]#$#//scriptlet('name', 'arg', ...)
            if let range = line.range(of: "#$#//scriptlet(") {
                let domainsPart = String(line[..<range.lowerBound])
                let callPart = String(line[range.upperBound...])
                guard let call = parseScriptletCall(callPart) else { continue }
                guard supportedScriptlets.contains(call.name) else {
                    parsed.unsupportedScriptlets.insert(call.name)
                    continue
                }
                let domains = parseDomainList(domainsPart)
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
                continue
            }
            if line.contains("#%#") { continue }

            // Cosmetic exception: [domains]#@#selector
            if let range = line.range(of: "#@#") {
                let domainsPart = String(line[..<range.lowerBound])
                let selector = String(line[range.upperBound...])
                guard isPlainSelector(selector) else { continue }
                let domains = parseDomainList(domainsPart)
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
                guard isPlainSelector(selector) else { continue }
                let domains = parseDomainList(domainsPart)
                if domains.isEmpty {
                    if parsed.genericSelectors.count < maxGenericSelectors,
                       !parsed.genericSelectors.contains(selector) {
                        parsed.genericSelectors.append(selector)
                    }
                } else if domainSelectorCount < maxDomainSelectorsTotal {
                    for domain in domains
                    where !(parsed.domainSelectors[domain]?.contains(selector) ?? false) {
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
    /// (negated entries are dropped; the rule still applies elsewhere).
    private static func parseDomainList(_ part: String) -> [String] {
        part.split(separator: ",").compactMap { raw in
            let domain = raw.trimmingCharacters(in: .whitespaces).lowercased()
            guard !domain.isEmpty, !domain.hasPrefix("~"),
                  domain.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "." || $0 == "-" })
            else { return nil }
            return domain
        }
    }

    /// Only plain CSS selectors are injected. Extended-CSS pseudo-classes
    /// (:has-text, :contains, :xpath, :style, :remove, :-abp-…) need an
    /// engine WebKit does not provide here, so those rules are skipped.
    private static func isPlainSelector(_ selector: String) -> Bool {
        guard !selector.isEmpty, selector.count <= 512 else { return false }
        let lowered = selector.lowercased()
        for marker in [":has-text", ":contains", ":xpath", ":style(", ":remove(",
                       ":-abp-", ":matches-css", ":matches-attr", ":upward",
                       ":has(", ":not(", "{", "}", "<", ">", ";"] {
            // Note: ">" is the child combinator in plain CSS; only reject it
            // when it looks like markup. Handled below.
            if marker == ">" { continue }
            if lowered.contains(marker) { return false }
        }
        if selector.contains("<") { return false }
        return true
    }

    /// Parse `'name', 'arg1', 'arg2')` (the part after `//scriptlet(`).
    private static func parseScriptletCall(_ part: String) -> ScriptletCall? {
        var args: [String] = []
        var current = ""
        var quote: Character?
        var escaped = false
        for ch in part {
            if escaped {
                current.append(ch)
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
                quote = ch
            case ",":
                args.append(current.trimmingCharacters(in: .whitespaces))
                current = ""
            case ")":
                args.append(current.trimmingCharacters(in: .whitespaces))
                let cleaned = args.filter { !$0.isEmpty }
                guard let name = cleaned.first else { return nil }
                return ScriptletCall(name: name, args: Array(cleaned.dropFirst()))
            default:
                current.append(ch)
            }
        }
        return nil
    }

    // MARK: - Curated site rules (always applied, survive filter updates)

    private static func mergeCurated(into parsed: inout Parsed) {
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
        let rules = parsed()
        var parts: [String] = [scriptletLibrary, jsonPruneScript, videoSiteScript]

        // Host scriptlets (prioritize the video site, then first-seen).
        var scriptletMap: [String: [[Any]]] = [:]
        var scriptletBudget = 384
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
              generic.forEach(function(c) {
                window.__skylarkScriptlets.run(c[0], c[1]);
              });
              Object.keys(byDomain).forEach(function(domain) {
                if (host === domain || host.endsWith('.' + domain)) {
                  byDomain[domain].forEach(function(c) {
                    window.__skylarkScriptlets.run(c[0], c[1]);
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
            var budget = 8_000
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
              var selectors = generic.slice();
              var excepted = {};
              Object.keys(byDomain).forEach(function(domain) {
                if (host === domain || host.endsWith('.' + domain)) {
                  selectors = selectors.concat(byDomain[domain]);
                }
              });
              Object.keys(exceptions).forEach(function(domain) {
                if (host === domain || host.endsWith('.' + domain)) {
                  exceptions[domain].forEach(function(sel) { excepted[sel] = true; });
                }
              });
              selectors = selectors.filter(function(sel) { return !excepted[sel]; });
              if (!selectors.length) return;
              window.__skylarkCosmetic = window.__skylarkCosmetic || [];
              window.__skylarkCosmetic = window.__skylarkCosmetic.concat(selectors);
              \(cssInjectorJS)
            })();
            """)
        }
        return parts.joined(separator: "\n")
    }

    /// Video-site domains first, then the rest in first-seen order.
    private static func prioritized(_ domains: [String]) -> [String] {
        let first = domains.filter {
            $0 == videoSiteHost || $0.hasSuffix("." + videoSiteHost)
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
        guard !selectors.isEmpty else { return nil }
        return """
        (function() {
          window.__skylarkCosmetic = window.__skylarkCosmetic || [];
          window.__skylarkCosmetic = window.__skylarkCosmetic.concat(\(jsonArray(selectors)));
          \(cssInjectorJS)
        })();
        """
    }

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
        if (raw !== '' && !isNaN(num)) return num;
        return raw;
      }
      function matchesPattern(pattern, text) {
        if (!pattern) return true;
        try {
          var m = pattern.match(/^\/(.+)\/([a-z]*)$/);
          if (m) return new RegExp(m[1], m[2]).test(text);
        } catch (e) {}
        return text.indexOf(pattern) !== -1;
      }
      var pruneKeys = ['adPlacements','playerAds','adSlots','adBreakParams',
        'adBreakHeartbeatParams','playerAdParams','enforcementMessageViewModel',
        'adServingData','instreamAdBreakParams'];
      var prunePaths = [];
      function pruneObject(root) {
        if (!root || typeof root !== 'object') return root;
        var seen = (typeof WeakSet !== 'undefined') ? new WeakSet() : null;
        var budget = 20000;
        (function walk(node, depth) {
          if (!node || typeof node !== 'object' || depth > 14 || budget-- <= 0) return;
          if (seen) { if (seen.has(node)) return; seen.add(node); }
          if (Array.isArray(node)) {
            for (var i = 0; i < node.length; i++) walk(node[i], depth + 1);
            return;
          }
          pruneKeys.forEach(function(k) { if (k in node) delete node[k]; });
          Object.keys(node).forEach(function(k) { walk(node[k], depth + 1); });
        })(root, 0);
        prunePaths.forEach(function(path) {
          var parts = path.split('.');
          (function del(node, i) {
            if (!node || typeof node !== 'object') return;
            if (i === parts.length - 1) {
              if (parts[i] === '*') Object.keys(node).forEach(function(k){ delete node[k]; });
              else delete node[parts[i]];
              return;
            }
            if (parts[i] === '*') Object.keys(node).forEach(function(k){ del(node[k], i + 1); });
            else del(node[parts[i]], i + 1);
          })(root, 0);
        });
        return root;
      }
      function textMayContainAds(text) {
        if (typeof text !== 'string') return false;
        for (var i = 0; i < pruneKeys.length; i++) {
          if (text.indexOf(pruneKeys[i]) !== -1) return true;
        }
        return prunePaths.length > 0;
      }
      var pruneInstalled = false;
      function installPrune() {
        if (pruneInstalled) return;
        pruneInstalled = true;
        try {
          var origParse = JSON.parse;
          JSON.parse = function(text, reviver) {
            var result = origParse.apply(JSON, arguments);
            try { if (textMayContainAds(text)) pruneObject(result); } catch (e) {}
            return result;
          };
        } catch (e) {}
        try {
          if (window.Response && Response.prototype.json) {
            var origJson = Response.prototype.json;
            Response.prototype.json = function() {
              return origJson.apply(this, arguments).then(function(v) {
                try { pruneObject(v); } catch (e) {}
                return v;
              });
            };
          }
        } catch (e) {}
        try {
          if (window.fetch) {
            var origFetch = window.fetch;
            window.fetch = function() {
              return origFetch.apply(window, arguments).then(function(response) {
                try {
                  var type = response.headers && response.headers.get('content-type') || '';
                  var length = parseInt(response.headers && response.headers.get('content-length') || '0', 10);
                  if (!response.ok || type.indexOf('json') === -1 || length > 5000000) return response;
                  return response.clone().text().then(function(text) {
                    if (!textMayContainAds(text)) return response;
                    try {
                      var pruned = JSON.stringify(pruneObject(JSON.parse(text)));
                      var headers = new Headers(response.headers);
                      headers.delete('content-length');
                      headers.delete('content-encoding');
                      return new Response(pruned, {
                        status: response.status, statusText: response.statusText,
                        headers: headers
                      });
                    } catch (e) { return response; }
                  }, function() { return response; });
                } catch (e) { return response; }
              });
            };
          }
        } catch (e) {}
        try {
          var proto = window.XMLHttpRequest && XMLHttpRequest.prototype;
          if (proto) {
            var textDesc = Object.getOwnPropertyDescriptor(proto, 'responseText');
            var respDesc = Object.getOwnPropertyDescriptor(proto, 'response');
            var cache = (typeof WeakMap !== 'undefined') ? new WeakMap() : null;
            if (textDesc && textDesc.get && textDesc.configurable) {
              Object.defineProperty(proto, 'responseText', {
                configurable: true, enumerable: textDesc.enumerable,
                get: function() {
                  var raw = textDesc.get.call(this);
                  try {
                    if (this.readyState === 4 && (!this.responseType || this.responseType === 'text') &&
                        textMayContainAds(raw)) {
                      if (cache && cache.has(this)) return cache.get(this);
                      var out = JSON.stringify(pruneObject(JSON.parse(raw)));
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
                    if (this.readyState === 4 && this.responseType === 'json') pruneObject(raw);
                  } catch (e) {}
                  return raw;
                }
              });
            }
          }
        } catch (e) {}
        // Trap well-known player-data globals: prune on assignment.
        ['ytInitialPlayerResponse','ytInitialData','ytplayer'].forEach(function(name) {
          try {
            var current = window[name];
            if (current && typeof current === 'object') pruneObject(current);
            Object.defineProperty(window, name, {
              configurable: true, enumerable: true,
              get: function() { return current; },
              set: function(v) {
                try { if (v && typeof v === 'object') pruneObject(v); } catch (e) {}
                current = v;
              }
            });
          } catch (e) {}
        });
      }
      window.__skylarkPrune = {
        install: installPrune,
        prune: pruneObject,
        addPaths: function(args) {
          (args || []).forEach(function(arg) {
            String(arg).split(/\s+/).forEach(function(path) {
              if (path) prunePaths.push(path);
            });
          });
          installPrune();
        }
      };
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
        'set-constant': function(chain, raw) {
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
        },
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
        'json-prune': function() {
          window.__skylarkPrune.addPaths(Array.prototype.slice.call(arguments));
        },
        'json-prune-fetch-response': function() {
          window.__skylarkPrune.addPaths(Array.prototype.slice.call(arguments));
        },
        'json-prune-xhr-response': function() {
          window.__skylarkPrune.addPaths(Array.prototype.slice.call(arguments));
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
