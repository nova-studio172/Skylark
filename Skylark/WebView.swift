import CoreLocation
import SwiftUI
import WebKit

enum WebViewConfigurator {
    static let desktopUA = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15"

    /// Document-start script that removes WebRTC entry points.
    /// WKWebView has no native WebRTC switch, so this is best-effort:
    /// page scripts can no longer construct RTCPeerConnection, which stops
    /// WebRTC IP leakage from normal page JS.
    static let webRTCBlockScript = """
    (function() {
      var names = ['RTCPeerConnection','webkitRTCPeerConnection','RTCDataChannel',
                   'RTCSessionDescription','RTCIceCandidate','RTCRtpSender',
                   'RTCRtpReceiver','RTCDTMFSender'];
      names.forEach(function(n) {
        try { Object.defineProperty(window, n, {value: undefined, writable: false, configurable: false}); } catch(e) {}
        try { delete window[n]; } catch(e) {}
      });
      try {
        if (navigator.mediaDevices && navigator.mediaDevices.getUserMedia) {
          var orig = navigator.mediaDevices.getUserMedia.bind(navigator.mediaDevices);
          navigator.mediaDevices.getUserMedia = function(c) {
            return Promise.reject(new DOMException('WebRTC disabled in Skylark', 'NotAllowedError'));
          };
        }
      } catch(e) {}
    })();
    """

    /// Document-start guard against app redirects from page JS: custom
    /// scheme anchor clicks, window.open, location.assign/replace and form
    /// actions are cancelled in-page. Universal (https) links are handled
    /// natively in decidePolicyFor by re-issuing them as programmatic
    /// loads, which iOS does not route to apps.
    static let appRedirectGuardScript = """
    (function() {
      if (window.__skylarkRedirectGuard) return;
      window.__skylarkRedirectGuard = true;
      function isWeb(url) {
        try {
          var scheme = new URL(url, location.href).protocol.toLowerCase();
          return scheme === 'http:' || scheme === 'https:' || scheme === 'about:' ||
                 scheme === 'data:' || scheme === 'blob:' || scheme === 'file:';
        } catch (e) { return true; }
      }
      document.addEventListener('click', function(event) {
        var node = event.target;
        while (node && node.tagName !== 'A') node = node.parentElement;
        if (node && node.href && !isWeb(node.href)) {
          event.preventDefault();
          event.stopPropagation();
        }
      }, true);
      document.addEventListener('submit', function(event) {
        var form = event.target;
        if (form && form.action && !isWeb(form.action)) {
          event.preventDefault();
          event.stopPropagation();
        }
      }, true);
      try {
        var origOpen = window.open;
        window.open = function(url) {
          if (url && !isWeb(String(url))) return null;
          return origOpen.apply(window, arguments);
        };
      } catch (e) {}
      try {
        var origAssign = location.assign.bind(location);
        var origReplace = location.replace.bind(location);
        location.assign = function(url) { if (isWeb(String(url))) origAssign(url); };
        location.replace = function(url) { if (isWeb(String(url))) origReplace(url); };
      } catch (e) {}
    })();
    """

    /// WKWebView has no geolocation API. This override routes
    /// navigator.geolocation through the native site-permission flow
    /// (`skylarkPermission` handler); the native side answers via
    /// `window.__skylarkGeoResult(id, ok, latitudeOrErrorCode, ...)`.
    static let geolocationScript = #"""
    (function() {
      if (window.__skylarkGeolocation) return;
      window.__skylarkGeolocation = true;
      var callbacks = {};
      var nextID = 1;
      window.__skylarkGeoResult = function(id, ok, latitude, longitude, accuracy) {
        var entry = callbacks[id];
        if (!entry) return;
        delete callbacks[id];
        if (ok) {
          entry.success({
            coords: {
              latitude: latitude, longitude: longitude, accuracy: accuracy,
              altitude: null, altitudeAccuracy: null, heading: null, speed: null
            },
            timestamp: Date.now()
          });
        } else {
          entry.error({
            code: latitude, // native side passes the error code here
            message: latitude === 1 ? 'User denied geolocation' : 'Position unavailable',
            PERMISSION_DENIED: 1, POSITION_UNAVAILABLE: 2, TIMEOUT: 3
          });
        }
      };
      function request(success, error) {
        var id = nextID++;
        callbacks[id] = {
          success: typeof success === 'function' ? success : function() {},
          error: typeof error === 'function' ? error : function() {}
        };
        try {
          window.webkit.messageHandlers.skylarkPermission.postMessage({
            kind: 'geolocation', id: id, host: location.hostname.toLowerCase()
          });
        } catch (e) {
          window.__skylarkGeoResult(id, false, 2, 0, 0);
        }
        return id;
      }
      try {
        Object.defineProperty(navigator, 'geolocation', {
          configurable: true,
          value: {
            getCurrentPosition: function(success, error) { request(success, error); },
            watchPosition: function(success, error) { return request(success, error); },
            clearWatch: function(id) { delete callbacks[id]; }
          }
        });
      } catch (e) {}
    })();
    """#

    @MainActor
    static func makeWebView(tab: BrowserTab, store: BrowserStore) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = tab.isPrivate ? .nonPersistent() : .default()
        config.allowsInlineMediaPlayback = true
        config.defaultWebpagePreferences.preferredContentMode =
            tab.desktopMode ? .desktop : .recommended
        let webView = WKWebView(frame: .zero, configuration: config)
        webView.allowsBackForwardNavigationGestures = true
        apply(to: webView, tab: tab, store: store)
        return webView
    }

    /// (Re)apply UA, user scripts and content rules. Safe to call on live views;
    /// script/rule changes take effect on next navigation.
    @MainActor
    static func apply(to webView: WKWebView, tab: BrowserTab, store: BrowserStore) {
        if tab.desktopMode {
            webView.customUserAgent = store.settings.effectiveUserAgent ?? desktopUA
        } else {
            webView.customUserAgent = store.settings.effectiveUserAgent
        }
        webView.configuration.defaultWebpagePreferences.preferredContentMode =
            tab.desktopMode ? .desktop : .recommended

        let controller = webView.configuration.userContentController
        controller.removeAllUserScripts()
        // Message handlers: remove before re-adding so repeated apply()
        // calls never stack duplicates or keep a stale store alive.
        controller.removeScriptMessageHandler(forName: "skylarkAutofill")
        controller.removeScriptMessageHandler(forName: "skylarkPermission")
        let messageHandler = SkylarkScriptMessageHandler(store: store)
        controller.add(messageHandler, name: "skylarkAutofill")
        controller.add(messageHandler, name: "skylarkPermission")
        // Every script runs in the page content world explicitly.
        // WKUserScript's default (.defaultClient) is an isolated world:
        // JSON.parse/fetch/XHR traps and navigator overrides installed
        // there are invisible to page JS, which silently disabled the
        // ad-pruning and privacy layers.
        if store.settings.disableWebRTC {
            controller.addUserScript(WKUserScript(
                source: webRTCBlockScript,
                injectionTime: .atDocumentStart,
                forMainFrameOnly: false,
                in: .page))
        }
        if store.settings.blockAppRedirects {
            controller.addUserScript(WKUserScript(
                source: appRedirectGuardScript,
                injectionTime: .atDocumentStart,
                forMainFrameOnly: false,
                in: .page))
        }
        if store.settings.adBlockEnabled {
            // Every frame: player/ad iframes need the same treatment.
            controller.addUserScript(WKUserScript(
                source: AdScripts.documentStartScript(
                    cosmetic: store.settings.cosmeticFilteringEnabled),
                injectionTime: .atDocumentStart,
                forMainFrameOnly: false,
                in: .page))
        }
        if let privacyScript = PrivacyScripts.documentStartScript(
            settings: store.settings) {
            controller.addUserScript(WKUserScript(
                source: privacyScript,
                injectionTime: .atDocumentStart,
                forMainFrameOnly: false,
                in: .page))
        }
        controller.addUserScript(WKUserScript(
            source: geolocationScript,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: false,
            in: .page))
        if store.settings.savePasswords || store.settings.autofillCards
            || store.settings.autofillAddresses {
            controller.addUserScript(WKUserScript(
                source: PrivacyScripts.autofillDetectionScript,
                injectionTime: .atDocumentStart,
                forMainFrameOnly: false,
                in: .page))
        }
        for script in store.userscripts where script.enabled {
            controller.addUserScript(WKUserScript(
                source: wrappedUserscript(script),
                injectionTime: script.runAtStart ? .atDocumentStart : .atDocumentEnd,
                forMainFrameOnly: true,
                in: .page))
        }

        controller.removeAllContentRuleLists()
        let generation = nextApplyGeneration(for: webView)
        // Full blocking list when content blocking is on; cookies-only
        // list when only cross-site tracking prevention is on.
        let blocking = store.settings.adBlockEnabled
        if blocking || store.settings.preventCrossSiteTracking {
            if let ready = AdBlock.readyRuleList(blocking: blocking) {
                // Synchronous attach: covered before first navigation.
                controller.add(ready)
            } else {
                Task { @MainActor in
                    guard let list = await AdBlock.compiledRuleList(blocking: blocking),
                          applyGeneration(for: webView) == generation,
                          store.settings.adBlockEnabled == blocking,
                          blocking || store.settings.preventCrossSiteTracking
                    else { return }
                    controller.add(list)
                }
            }
        }
    }

    // Guards against a stale async rule-list attach landing after settings
    // changed (e.g. ad blocking turned off while compiling).
    private static var applyGenerations: [ObjectIdentifier: Int] = [:]

    @MainActor
    private static func nextApplyGeneration(for webView: WKWebView) -> Int {
        let key = ObjectIdentifier(webView)
        let next = (applyGenerations[key] ?? 0) + 1
        applyGenerations[key] = next
        return next
    }

    @MainActor
    private static func applyGeneration(for webView: WKWebView) -> Int {
        applyGenerations[ObjectIdentifier(webView)] ?? 0
    }

    private static func wrappedUserscript(_ script: Userscript) -> String {
        let match = script.match.trimmingCharacters(in: .whitespaces)
        guard !match.isEmpty, match != "*" else { return script.code }
        let escaped = match
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "'", with: "\\'")
        return """
        (function() {
          if (location.hostname.indexOf('\(escaped)') === -1 &&
              location.href.indexOf('\(escaped)') === -1) { return; }
          \(script.code)
        })();
        """
    }
}

struct WebView: UIViewRepresentable {
    let tab: BrowserTab
    @ObservedObject var store: BrowserStore

    func makeCoordinator() -> Coordinator {
        Coordinator(tabID: tab.id, store: store)
    }

    func makeUIView(context: Context) -> WKWebView {
        if let existing = store.webViews[tab.id] {
            existing.navigationDelegate = context.coordinator
            existing.uiDelegate = context.coordinator
            return existing
        }
        let webView = WebViewConfigurator.makeWebView(tab: tab, store: store)
        webView.navigationDelegate = context.coordinator
        webView.uiDelegate = context.coordinator
        context.coordinator.observe(webView)
        store.register(webView: webView, for: tab.id)
        return webView
    }

    func updateUIView(_ webView: WKWebView, context: Context) {}

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate, WKDownloadDelegate {
        let tabID: UUID
        weak var store: BrowserStore?
        private var observations: [NSKeyValueObservation] = []
        private var downloadIDs: [ObjectIdentifier: UUID] = [:]

        init(tabID: UUID, store: BrowserStore) {
            self.tabID = tabID
            self.store = store
        }

        func observe(_ webView: WKWebView) {
            observations = [
                webView.observe(\.estimatedProgress, options: [.new]) { [weak self] view, _ in
                    Task { @MainActor in
                        self?.store?.updateTab(self?.tabID ?? UUID()) {
                            $0.progress = view.estimatedProgress
                            $0.isLoading = view.isLoading
                        }
                    }
                },
                webView.observe(\.title, options: [.new]) { [weak self] view, _ in
                    Task { @MainActor in
                        guard let self else { return }
                        self.store?.updateTab(self.tabID) { $0.title = view.title ?? "" }
                    }
                },
                webView.observe(\.url, options: [.new]) { [weak self] view, _ in
                    Task { @MainActor in
                        guard let self else { return }
                        self.store?.updateTab(self.tabID) {
                            $0.urlString = view.url?.absoluteString ?? ""
                            $0.canGoBack = view.canGoBack
                            $0.canGoForward = view.canGoForward
                        }
                    }
                },
            ]
        }

        // MARK: - Navigation policy (app-redirect blocking + downloads)

        /// URLs we re-issued programmatically, with expiry. The re-issued
        /// load arrives as navigationType .other and must be allowed once;
        /// without the memo it would loop through the bypass again.
        private var programmaticMemo: [String: Date] = [:]

        private func markProgrammatic(_ url: URL) {
            programmaticMemo[url.absoluteString] = Date().addingTimeInterval(3)
        }

        private func consumeProgrammatic(_ url: URL) -> Bool {
            guard let expiry = programmaticMemo.removeValue(forKey: url.absoluteString)
            else { return false }
            return expiry > Date()
        }

        func webView(_ webView: WKWebView,
                     decidePolicyFor navigationAction: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            guard let store, let url = navigationAction.request.url else {
                decisionHandler(.allow)
                return
            }
            let scheme = (url.scheme ?? "").lowercased()
            let webSchemes = ["http", "https", "about", "data", "blob", "file"]
            if !webSchemes.contains(scheme) {
                if store.settings.blockAppRedirects {
                    store.showToast(String(localized: "Blocked app redirect") + ": \(scheme)://")
                    decisionHandler(.cancel)
                } else {
                    UIApplication.shared.open(url)
                    decisionHandler(.cancel)
                }
                return
            }
            // <a download> links: hand GET downloads to the background engine.
            if navigationAction.shouldPerformDownload, scheme.hasPrefix("http"),
               (navigationAction.request.httpMethod ?? "GET") == "GET" {
                DownloadManager.shared.startFromWebView(webView, url: url)
                decisionHandler(.cancel)
                return
            }
            let isPrivate = store.tabs.first { $0.id == tabID }?.isPrivate ?? false
            // target=_blank / window.open: new tab, loaded programmatically
            // by the store, so it cannot escape to an app either.
            // WKNavigationAction carries no user-gesture info, so popup
            // blocking uses navigationType as the heuristic: a tapped
            // target=_blank link is .linkActivated and opens a tab;
            // window.open from page JS is .other and is dropped when
            // blockPopups is on.
            if navigationAction.targetFrame == nil, scheme.hasPrefix("http") {
                if store.settings.blockPopups,
                   navigationAction.navigationType != .linkActivated {
                    store.showToast(String(localized: "Blocked popup"))
                    decisionHandler(.cancel)
                    return
                }
                store.addTab(private: isPrivate, url: url)
                decisionHandler(.cancel)
                return
            }
            // Universal-link bypass: a tapped https link (.linkActivated)
            // or a JS-driven main-frame GET (.other, not one of ours) can be
            // routed by iOS to an installed app after .allow. Cancelling
            // and re-issuing the same request via load() makes it a
            // programmatic navigation, which stays in the web view.
            // Back/forward, reload, subframes, form posts and same-document
            // fragment jumps are left alone.
            if store.settings.blockAppRedirects, scheme.hasPrefix("http"),
               navigationAction.targetFrame?.isMainFrame == true,
               (navigationAction.request.httpMethod ?? "GET") == "GET",
               navigationAction.request.httpBody == nil {
                switch navigationAction.navigationType {
                case .linkActivated:
                    if isSameDocumentFragment(url, current: webView.url) {
                        decisionHandler(.allow)
                        return
                    }
                    decisionHandler(.cancel)
                    markProgrammatic(url)
                    webView.load(navigationAction.request)
                    return
                case .other:
                    if consumeProgrammatic(url) {
                        decisionHandler(.allow)
                        return
                    }
                    // Address-bar / pending loads are marked by the store
                    // path below via loadProgrammatically; anything else
                    // here is page-driven (JS location, meta refresh,
                    // redirect chain rooted in a tap).
                    decisionHandler(.cancel)
                    markProgrammatic(url)
                    webView.load(navigationAction.request)
                    return
                default:
                    break
                }
            }
            decisionHandler(.allow)
        }

        private func isSameDocumentFragment(_ url: URL, current: URL?) -> Bool {
            guard let current, url.fragment != nil else { return false }
            var a = URLComponents(url: url, resolvingAgainstBaseURL: false)
            var b = URLComponents(url: current, resolvingAgainstBaseURL: false)
            a?.fragment = nil
            b?.fragment = nil
            return a?.url == b?.url
        }

        /// window.open / target=_blank from the UI delegate: never hand the
        /// URL to the system; open a tab (or drop custom schemes when
        /// blocking). Returning nil means the page gets no window handle.
        func webView(_ webView: WKWebView,
                     createWebViewWith configuration: WKWebViewConfiguration,
                     for navigationAction: WKNavigationAction,
                     windowFeatures: WKWindowFeatures) -> WKWebView? {
            guard let store, let url = navigationAction.request.url else { return nil }
            let scheme = (url.scheme ?? "").lowercased()
            if scheme == "http" || scheme == "https" {
                if store.settings.blockPopups,
                   navigationAction.navigationType != .linkActivated {
                    store.showToast(String(localized: "Blocked popup"))
                    return nil
                }
                let isPrivate = store.tabs.first { $0.id == tabID }?.isPrivate ?? false
                store.addTab(private: isPrivate, url: url)
            } else if !store.settings.blockAppRedirects,
                      !["about", "data", "blob", "file"].contains(scheme) {
                UIApplication.shared.open(url)
            }
            return nil
        }

        // MARK: - Site permissions (camera / microphone)

        func webView(_ webView: WKWebView,
                     requestMediaCapturePermissionFor origin: WKSecurityOrigin,
                     initiatedByFrame frame: WKFrameInfo,
                     type: WKMediaCaptureType,
                     decisionHandler: @escaping (WKPermissionDecision) -> Void) {
            guard let store else {
                decisionHandler(.deny)
                return
            }
            let host = origin.host.isEmpty
                ? (webView.url?.host ?? "") : origin.host
            let kind: String
            switch type {
            case .camera: kind = "camera"
            case .microphone: kind = "microphone"
            case .cameraAndMicrophone: kind = "cameraAndMicrophone"
            @unknown default: kind = "cameraAndMicrophone"
            }
            switch store.permissionDecision(host: host, kind: kind) {
            case "allow":
                decisionHandler(.grant)
            case "deny":
                decisionHandler(.deny)
            default:
                Task { @MainActor in
                    let allowed = await store.requestPermission(host: host, kind: kind)
                    store.recordPermission(host: host, kind: kind,
                                           decision: allowed ? "allow" : "deny")
                    decisionHandler(allowed ? .grant : .deny)
                }
            }
        }

        // MARK: - Long-press link actions (Safari-style)

        func webView(_ webView: WKWebView,
                     contextMenuConfigurationForElement elementInfo: WKContextMenuElementInfo,
                     completionHandler: @escaping (UIContextMenuConfiguration?) -> Void) {
            guard let store, let linkURL = elementInfo.linkURL else {
                completionHandler(nil)
                return
            }
            let isPrivate = store.tabs.first { $0.id == tabID }?.isPrivate ?? false
            let configuration = UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { _ in
                UIMenu(children: [
                    UIAction(title: String(localized: "Open"),
                             image: UIImage(systemName: "arrow.up.forward.app")) { _ in
                        Task { @MainActor in webView.load(URLRequest(url: linkURL)) }
                    },
                    UIAction(title: String(localized: "Open in New Tab"),
                             image: UIImage(systemName: "plus.square.on.square")) { _ in
                        Task { @MainActor in store.addTab(private: isPrivate, url: linkURL) }
                    },
                    UIAction(title: String(localized: "Copy Link"),
                             image: UIImage(systemName: "doc.on.doc")) { _ in
                        UIPasteboard.general.url = linkURL
                    },
                    UIAction(title: String(localized: "Share"),
                             image: UIImage(systemName: "square.and.arrow.up")) { _ in
                        Task { @MainActor in
                            let sheet = UIActivityViewController(
                                activityItems: [linkURL], applicationActivities: nil)
                            UIApplication.shared.connectedScenes
                                .compactMap { $0 as? UIWindowScene }
                                .first?.windows.first { $0.isKeyWindow }?
                                .rootViewController?.present(sheet, animated: true)
                        }
                    },
                    UIAction(title: String(localized: "Download Link"),
                             image: UIImage(systemName: "arrow.down.circle")) { _ in
                        Task { @MainActor in
                            DownloadManager.shared.startFromWebView(webView, url: linkURL)
                        }
                    },
                ])
            }
            completionHandler(configuration)
        }

        func webView(_ webView: WKWebView,
                     decidePolicyFor navigationResponse: WKNavigationResponse,
                     decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
            let response = navigationResponse.response
            let disposition = (response as? HTTPURLResponse)?
                .value(forHTTPHeaderField: "Content-Disposition") ?? ""
            if !navigationResponse.canShowMIMEType || disposition.lowercased().contains("attachment") {
                // Known http(s) URL: background (segmented) engine.
                // POST/blob/data responses keep WKDownload (foreground only).
                if let url = response.url, let scheme = url.scheme?.lowercased(),
                   scheme == "http" || scheme == "https" {
                    DownloadManager.shared.startFromWebView(
                        webView, url: url,
                        suggestedFilename: response.suggestedFilename)
                    decisionHandler(.cancel)
                } else {
                    decisionHandler(.download)
                }
            } else {
                decisionHandler(.allow)
            }
        }

        func webView(_ webView: WKWebView, navigationAction: WKNavigationAction,
                     didBecome download: WKDownload) {
            download.delegate = self
        }

        func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse,
                     didBecome download: WKDownload) {
            download.delegate = self
        }

        func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
            // Host is known now: apply host-specific cosmetic/scriptlet rules
            // from the filter list (generic + curated rules already ran at
            // document start).
            guard let store, store.settings.adBlockEnabled,
                  store.settings.cosmeticFilteringEnabled,
                  let host = webView.url?.host,
                  let script = AdScripts.hostScript(forHost: host) else { return }
            webView.evaluateJavaScript(script, in: nil, in: .page) { _, _ in }
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            guard let store else { return }
            let tab = store.tabs.first { $0.id == tabID }
            store.updateTab(tabID) {
                $0.isLoading = false
                $0.progress = 1
                $0.canGoBack = webView.canGoBack
                $0.canGoForward = webView.canGoForward
                $0.title = webView.title ?? $0.title
                $0.urlString = webView.url?.absoluteString ?? $0.urlString
            }
            if let tab, let url = webView.url {
                store.recordHistory(title: webView.title ?? url.absoluteString,
                                    urlString: url.absoluteString,
                                    isPrivate: tab.isPrivate)
            }
            // Autofill: offer saved credentials/card/address for this
            // host by evaluating the store-built fill script in the
            // page world.
            if store.settings.savePasswords || store.settings.autofillCards
                || store.settings.autofillAddresses,
               let host = webView.url?.host,
               let fillScript = store.autofillScript(forHost: host) {
                webView.evaluateJavaScript(fillScript, in: nil, in: .page) { _, _ in }
            }
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            store?.updateTab(tabID) { $0.isLoading = false }
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!,
                     withError error: Error) {
            store?.updateTab(tabID) { $0.isLoading = false }
            let nsError = error as NSError
            if nsError.code != NSURLErrorCancelled {
                store?.showToast(error.localizedDescription)
            }
        }

        // MARK: - WKDownloadDelegate

        func download(_ download: WKDownload,
                      decideDestinationUsing response: URLResponse,
                      suggestedFilename: String,
                      completionHandler: @escaping (URL?) -> Void) {
            let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            let folder = docs.appendingPathComponent("Downloads", isDirectory: true)
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            var destination = folder.appendingPathComponent(suggestedFilename)
            var counter = 1
            while FileManager.default.fileExists(atPath: destination.path) {
                let base = (suggestedFilename as NSString).deletingPathExtension
                let ext = (suggestedFilename as NSString).pathExtension
                let name = ext.isEmpty ? "\(base) (\(counter))" : "\(base) (\(counter)).\(ext)"
                destination = folder.appendingPathComponent(name)
                counter += 1
            }
            let item = DownloadItem(fileName: destination.lastPathComponent,
                                    filePath: destination.path,
                                    sourceURL: response.url?.absoluteString ?? "",
                                    date: Date(),
                                    state: "downloading")
            downloadIDs[ObjectIdentifier(download)] = item.id
            store?.addDownload(item)
            DownloadManager.shared.beginExternal(item)
            observeExternalProgress(download, id: item.id)
            store?.showToast(String(localized: "Downloading") + " \(item.fileName)")
            completionHandler(destination)
        }

        private var externalObservations: [UUID: NSKeyValueObservation] = [:]

        private func observeExternalProgress(_ download: WKDownload, id: UUID) {
            externalObservations[id] = download.progress.observe(
                \.fractionCompleted, options: [.new]) { progress, _ in
                Task { @MainActor in
                    DownloadManager.shared.updateExternal(id, progress: progress.fractionCompleted)
                }
            }
        }

        func downloadDidFinish(_ download: WKDownload) {
            guard let id = downloadIDs.removeValue(forKey: ObjectIdentifier(download)) else { return }
            externalObservations[id] = nil
            store?.updateDownload(id) {
                $0.isFinished = true; $0.state = "finished"; $0.progress = 1
            }
            DownloadManager.shared.finishExternal(id, failed: false)
            store?.showToast(String(localized: "Download finished"))
        }

        func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
            guard let id = downloadIDs.removeValue(forKey: ObjectIdentifier(download)) else { return }
            externalObservations[id] = nil
            store?.updateDownload(id) {
                $0.failed = true; $0.isFinished = true; $0.state = "failed"
                $0.resumeData = resumeData
            }
            DownloadManager.shared.finishExternal(id, failed: true)
            store?.showToast(String(localized: "Download failed") + ": \(error.localizedDescription)")
        }
    }
}

/// Script message handler for autofill detection (`skylarkAutofill`)
/// and the geolocation permission override (`skylarkPermission`).
/// Registered in WebViewConfigurator.apply; the user content controller
/// retains it, and it holds the store weakly, so there is no cycle.
/// Page JS can post to these handlers too, so the host is always taken
/// from the web view's current URL, never trusted from the payload.
@MainActor
final class SkylarkScriptMessageHandler: NSObject, WKScriptMessageHandler,
    CLLocationManagerDelegate {
    private weak var store: BrowserStore?
    private let locationManager = CLLocationManager()
    private var pendingGeolocation: [(webView: WKWebView, id: Int)] = []

    init(store: BrowserStore) {
        self.store = store
        super.init()
        locationManager.delegate = self
        locationManager.desiredAccuracy = kCLLocationAccuracyHundredMeters
    }

    func userContentController(_ userContentController: WKUserContentController,
                               didReceive message: WKScriptMessage) {
        guard let store,
              var payload = message.body as? [String: Any] else { return }
        let host = message.webView?.url?.host ?? ""
        payload["host"] = host
        switch message.name {
        case "skylarkAutofill":
            store.handleAutofillMessage(payload)
        case "skylarkPermission":
            guard (payload["kind"] as? String) == "geolocation",
                  let id = (payload["id"] as? NSNumber)?.intValue,
                  let webView = message.webView else { return }
            handleGeolocation(host: host, id: id, webView: webView, store: store)
        default:
            break
        }
    }

    private func handleGeolocation(host: String, id: Int,
                                   webView: WKWebView, store: BrowserStore) {
        switch store.permissionDecision(host: host, kind: "geolocation") {
        case "allow":
            requestLocation(webView: webView, id: id)
        case "deny":
            answerGeolocation(webView: webView, id: id, errorCode: 1)
        default:
            Task { @MainActor in
                let allowed = await store.requestPermission(
                    host: host, kind: "geolocation")
                store.recordPermission(host: host, kind: "geolocation",
                                       decision: allowed ? "allow" : "deny")
                if allowed {
                    requestLocation(webView: webView, id: id)
                } else {
                    answerGeolocation(webView: webView, id: id, errorCode: 1)
                }
            }
        }
    }

    private func requestLocation(webView: WKWebView, id: Int) {
        switch locationManager.authorizationStatus {
        case .authorizedWhenInUse, .authorizedAlways:
            pendingGeolocation.append((webView, id))
            locationManager.requestLocation()
        case .notDetermined:
            pendingGeolocation.append((webView, id))
            locationManager.requestWhenInUseAuthorization()
        default:
            answerGeolocation(webView: webView, id: id, errorCode: 1)
        }
    }

    private func answerGeolocation(webView: WKWebView, id: Int, errorCode: Int) {
        webView.evaluateJavaScript(
            "window.__skylarkGeoResult && window.__skylarkGeoResult(\(id), false, \(errorCode), 0, 0);",
            in: nil, in: .page) { _, _ in }
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        guard !pendingGeolocation.isEmpty else { return }
        switch manager.authorizationStatus {
        case .authorizedWhenInUse, .authorizedAlways:
            manager.requestLocation()
        case .denied, .restricted:
            let pending = pendingGeolocation
            pendingGeolocation = []
            for entry in pending {
                answerGeolocation(webView: entry.webView, id: entry.id, errorCode: 1)
            }
        default:
            break
        }
    }

    func locationManager(_ manager: CLLocationManager,
                         didUpdateLocations locations: [CLLocation]) {
        let pending = pendingGeolocation
        pendingGeolocation = []
        guard let location = locations.last else {
            for entry in pending {
                answerGeolocation(webView: entry.webView, id: entry.id, errorCode: 2)
            }
            return
        }
        let latitude = location.coordinate.latitude
        let longitude = location.coordinate.longitude
        let accuracy = max(location.horizontalAccuracy, 0)
        for entry in pending {
            entry.webView.evaluateJavaScript(
                "window.__skylarkGeoResult && window.__skylarkGeoResult(\(entry.id), true, \(latitude), \(longitude), \(accuracy));",
                in: nil, in: .page) { _, _ in }
        }
    }

    func locationManager(_ manager: CLLocationManager,
                         didFailWithError error: Error) {
        let pending = pendingGeolocation
        pendingGeolocation = []
        for entry in pending {
            answerGeolocation(webView: entry.webView, id: entry.id, errorCode: 2)
        }
    }
}
