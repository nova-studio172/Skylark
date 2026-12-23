import CoreLocation
import UserNotifications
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


    /// WKWebView has no Web Notifications API. This shim routes
    /// Notification.requestPermission through the native site +
    /// system permission flow (`skylarkPermission` handler); the
    /// native side answers via `window.__skylarkPermissionResult`.
    /// Showing a notification posts back to native, which re-checks
    /// both permissions before scheduling a local notification.
    /// `navigator.permissions.query` is answered the same way for
    /// the kinds Skylark gates.
    static let notificationScript = #"""
    (function() {
      if (window.__skylarkNotifications) return;
      window.__skylarkNotifications = true;
      var callbacks = {};
      var nextID = 1;
      window.__skylarkPermissionResult = function(id, value) {
        var entry = callbacks[id];
        if (!entry) return;
        delete callbacks[id];
        entry(value);
      };
      function post(payload, callback) {
        var id = nextID++;
        callbacks[id] = callback;
        payload.id = id;
        payload.host = location.hostname.toLowerCase();
        try {
          window.webkit.messageHandlers.skylarkPermission.postMessage(payload);
        } catch (e) {
          window.__skylarkPermissionResult(id, 'denied');
        }
      }
      var permission = 'default';
      function SkylarkNotification(title, options) {
        options = options || {};
        this.title = String(title || '');
        this.body = String(options.body || '');
        this.tag = String(options.tag || '');
        this.onclick = null;
        this.onclose = null;
        this.onerror = null;
        this.onshow = null;
        // Native re-checks the stored site decision and the system
        // authorization, so this is safe even when `permission`
        // has not been refreshed since page load.
        try {
          window.webkit.messageHandlers.skylarkPermission.postMessage({
            kind: 'notificationShow',
            title: this.title,
            body: this.body,
            tag: this.tag,
            host: location.hostname.toLowerCase()
          });
        } catch (e) {}
      }
      SkylarkNotification.prototype.close = function() {
        if (typeof this.onclose === 'function') this.onclose();
      };
      SkylarkNotification.requestPermission = function(callback) {
        return new Promise(function(resolve) {
          post({kind: 'notifications'}, function(value) {
            permission = value === 'granted' ? 'granted' : 'denied';
            if (typeof callback === 'function') callback(permission);
            resolve(permission);
          });
        });
      };
      try {
        Object.defineProperty(SkylarkNotification, 'permission', {
          configurable: true,
          get: function() { return permission; }
        });
        Object.defineProperty(window, 'Notification', {
          configurable: true, writable: true, value: SkylarkNotification
        });
      } catch (e) {}
      try {
        if (navigator.permissions && navigator.permissions.query) {
          var origQuery = navigator.permissions.query.bind(navigator.permissions);
          navigator.permissions.query = function(descriptor) {
            var name = descriptor && descriptor.name;
            var kinds = {
              'notifications': 'notifications',
              'geolocation': 'location',
              'camera': 'camera',
              'microphone': 'microphone'
            };
            if (!kinds[name]) return origQuery(descriptor);
            return new Promise(function(resolve) {
              post({kind: 'permissionQuery', queryKind: kinds[name]},
                   function(state) {
                if (name === 'notifications' && state === 'granted') {
                  permission = 'granted';
                }
                resolve({
                  name: name,
                  state: state,
                  onchange: null,
                  addEventListener: function() {},
                  removeEventListener: function() {},
                  dispatchEvent: function() { return false; }
                });
              });
            });
          };
        }
      } catch (e) {}
    })();
    """#

    /// Website Settings guards for permissions WKWebView has no
    /// native delegate for: autoplay, persistent storage, DRM/EME,
    /// device services (USB/Bluetooth/HID/Serial) and local-network
    /// fetch/XHR. Each routes through the native site-permission
    /// flow (per-site exception, else global default, else prompt)
    /// via `skylarkPermission`; native answers through
    /// `window.__skylarkGenericPermissionResult`.
    static let sitePermissionsScript = #"""
(function() {
  if (window.__skylarkSitePermissions) return;
  window.__skylarkSitePermissions = true;
  var callbacks = {};
  var nextID = 1;
  window.__skylarkGenericPermissionResult = function(id, granted) {
    var entry = callbacks[id];
    if (!entry) return;
    delete callbacks[id];
    entry(!!granted);
  };
  function ask(kind) {
    return new Promise(function(resolve) {
      var id = nextID++;
      callbacks[id] = resolve;
      try {
        window.webkit.messageHandlers.skylarkPermission.postMessage({
          kind: 'genericPermission', queryKind: kind, id: id,
          host: location.hostname.toLowerCase()
        });
      } catch (e) {
        delete callbacks[id];
        resolve(false);
      }
    });
  }
  function denied(name) {
    return new DOMException('Permission denied', name || 'NotAllowedError');
  }

  // Autoplay: media that starts without a recent user gesture is
  // paused and routed through the site-permission flow; allowed
  // playback resumes, denied stays paused. User-initiated play
  // (tap/click/key shortly before) is never touched.
  var lastGesture = 0;
  ['pointerdown', 'touchstart', 'keydown', 'click'].forEach(function(type) {
    document.addEventListener(type, function() {
      lastGesture = Date.now();
    }, true);
  });
  document.addEventListener('play', function(event) {
    var media = event.target;
    if (!media || (media.tagName !== 'VIDEO' && media.tagName !== 'AUDIO')) return;
    if (Date.now() - lastGesture < 1500) return;
    if (media.__skylarkAutoplayApproved) return;
    if (media.__skylarkAutoplayChecking) { media.pause(); return; }
    media.__skylarkAutoplayChecking = true;
    media.pause();
    ask('autoplay').then(function(granted) {
      media.__skylarkAutoplayChecking = false;
      if (granted) {
        media.__skylarkAutoplayApproved = true;
        var p = media.play();
        if (p && p.catch) p.catch(function() {});
      }
    });
  }, true);

  // Persistent storage.
  try {
    if (navigator.storage && navigator.storage.persist) {
      var origPersist = navigator.storage.persist.bind(navigator.storage);
      navigator.storage.persist = function() {
        return ask('persistentStorage').then(function(granted) {
          return granted ? origPersist() : false;
        });
      };
    }
  } catch (e) {}

  // DRM / EME.
  try {
    if (navigator.requestMediaKeySystemAccess) {
      var origEME = navigator.requestMediaKeySystemAccess.bind(navigator);
      navigator.requestMediaKeySystemAccess = function(keySystem, configs) {
        return ask('drm').then(function(granted) {
          if (!granted) throw denied('NotSupportedError');
          return origEME(keySystem, configs);
        });
      };
    }
  } catch (e) {}

  // Device apps and services: WebUSB / WebBluetooth / WebHID / WebSerial.
  [['usb', 'requestDevice'], ['bluetooth', 'requestDevice'],
   ['hid', 'requestDevice'], ['serial', 'requestPort']].forEach(function(pair) {
    try {
      var api = navigator[pair[0]];
      if (!api || !api[pair[1]]) return;
      var orig = api[pair[1]].bind(api);
      api[pair[1]] = function() {
        var args = arguments;
        return ask('deviceServices').then(function(granted) {
          if (!granted) throw denied();
          return orig.apply(null, args);
        });
      };
    } catch (e) {}
  });

  // Local network devices: fetch/XHR to private, loopback or .local
  // hosts goes through the permission flow. fetch can wait for the
  // answer; XHR cannot, so it uses the last known decision and
  // triggers the prompt for next time when undecided.
  function isLocalURL(url) {
    try {
      var host = new URL(String(url), location.href).hostname.toLowerCase();
      if (host === 'localhost' || host.slice(-6) === '.local') return true;
      var m = host.match(/^(\d+)\.(\d+)\.(\d+)\.(\d+)$/);
      if (!m) return false;
      var a = +m[1], b = +m[2];
      return a === 10 || a === 127 || (a === 172 && b >= 16 && b <= 31) ||
             (a === 192 && b === 168) || (a === 169 && b === 254);
    } catch (e) { return false; }
  }
  var localDecision = null;
  try {
    var origFetch = window.fetch.bind(window);
    window.fetch = function(input, init) {
      var url = (input && input.url) ? input.url : input;
      if (!isLocalURL(url)) return origFetch(input, init);
      return ask('localNetwork').then(function(granted) {
        localDecision = granted;
        if (!granted) throw new TypeError('Local network access denied');
        return origFetch(input, init);
      });
    };
  } catch (e) {}
  try {
    var origOpen = XMLHttpRequest.prototype.open;
    XMLHttpRequest.prototype.open = function(method, url) {
      this.__skylarkLocalBlocked = isLocalURL(url) && localDecision !== true;
      if (isLocalURL(url) && localDecision === null) {
        ask('localNetwork').then(function(granted) { localDecision = granted; });
      }
      return origOpen.apply(this, arguments);
    };
    var origSend = XMLHttpRequest.prototype.send;
    XMLHttpRequest.prototype.send = function() {
      if (this.__skylarkLocalBlocked) {
        throw denied('SecurityError');
      }
      return origSend.apply(this, arguments);
    };
  } catch (e) {}
})();
"""#

    @MainActor
    static func makeWebView(tab: BrowserTab, store: BrowserStore) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = tab.isPrivate ? .nonPersistent() : .default()
        config.allowsInlineMediaPlayback = true
        // Autoplay default/exception for this tab's site: "block"
        // requires a user gesture for audio and video; "allow" and
        // "ask" leave playback to the JS guard, which prompts.
        let tabHost = URL(string: tab.urlString)?.host ?? ""
        if store.effectiveDecision(host: tabHost, kind: "autoplay") == "deny" {
            config.mediaTypesRequiringUserActionForPlayback = .all
        } else {
            config.mediaTypesRequiringUserActionForPlayback = []
        }
        config.defaultWebpagePreferences.preferredContentMode =
            store.effectiveDesktopMode(host: tabHost,
                                       tabDesktop: tab.desktopMode)
                ? .desktop : .recommended
        let webView = WKWebView(frame: .zero, configuration: config)
        webView.allowsBackForwardNavigationGestures = true
        // Page extends under the floating glass bottom bar; inset the
        // scrollable area so the page end can still be scrolled clear
        // of the capsule (48pt bar + paddings).
        webView.scrollView.contentInset.bottom = 72
        webView.scrollView.verticalScrollIndicatorInsets.bottom = 72
        apply(to: webView, tab: tab, store: store)
        return webView
    }

    /// (Re)apply UA, user scripts and content rules. Safe to call on live views;
    /// script/rule changes take effect on next navigation.
    @MainActor
    static func apply(to webView: WKWebView, tab: BrowserTab,
                      store: BrowserStore, hostOverride: String? = nil) {
        let host = hostOverride ?? webView.url?.host
            ?? URL(string: tab.urlString)?.host
        let desktop = store.effectiveDesktopMode(host: host,
                                                 tabDesktop: tab.desktopMode)
        if desktop {
            webView.customUserAgent = store.settings.effectiveUserAgent ?? desktopUA
        } else {
            webView.customUserAgent = store.settings.effectiveUserAgent
        }
        webView.configuration.defaultWebpagePreferences.preferredContentMode =
            desktop ? .desktop : .recommended
        if tab.desktopMode != desktop {
            store.updateTab(tab.id) { $0.desktopMode = desktop }
        }
        // Per-tab page zoom from the page menu stepper.
        webView.pageZoom = tab.pageZoom
        // Content blockers for this host: per-site exception from
        // the page menu wins over the global Settings toggle.
        let blocking = store.contentBlockingEnabled(forHost: host ?? "")

        let controller = webView.configuration.userContentController
        controller.removeAllUserScripts()
        // Message handlers: remove before re-adding so repeated apply()
        // calls never stack duplicates or keep a stale store alive.
        controller.removeScriptMessageHandler(forName: "skylarkAutofill")
        controller.removeScriptMessageHandler(forName: "skylarkPermission")
        controller.removeScriptMessageHandler(forName: "skylarkHideElement")
        let messageHandler = SkylarkScriptMessageHandler(store: store)
        controller.add(messageHandler, name: "skylarkAutofill")
        controller.add(messageHandler, name: "skylarkPermission")
        controller.add(messageHandler, name: "skylarkHideElement")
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
        if blocking {
            // Every frame: player/ad iframes need the same treatment.
            controller.addUserScript(WKUserScript(
                source: AdScripts.documentStartScript(
                    cosmetic: store.settings.cosmeticFilteringEnabled),
                injectionTime: .atDocumentStart,
                forMainFrameOnly: false,
                in: .page))
        }
        if !store.hiddenElementSelectors.isEmpty {
            // 隐藏干扰项目 selectors, keyed by host in the script
            // itself so one injection is correct on every site.
            controller.addUserScript(WKUserScript(
                source: hiddenElementsScript(
                    selectorsByHost: store.hiddenElementSelectors),
                injectionTime: .atDocumentStart,
                forMainFrameOnly: true,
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
        controller.addUserScript(WKUserScript(
            source: notificationScript,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: false,
            in: .page))
        controller.addUserScript(WKUserScript(
            source: sitePermissionsScript,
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
        // Full blocking list when content blocking is on for this
        // host; cookies-only list when only cross-site tracking
        // prevention is on.
        let cookiePolicy = AdBlock.crossSiteCookiePolicy
        if blocking || cookiePolicy.blockAll
            || !cookiePolicy.blockedHosts.isEmpty {
            if let ready = AdBlock.readyRuleList(blocking: blocking) {
                // Synchronous attach: covered before first navigation.
                controller.add(ready)
            } else {
                Task { @MainActor in
                    guard let list = await AdBlock.compiledRuleList(blocking: blocking),
                          applyGeneration(for: webView) == generation,
                          store.contentBlockingEnabled(
                              forHost: host ?? "") == blocking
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

    /// Cosmetic hiding for 隐藏干扰项目： one document-start script
    /// carrying every host's selectors; it applies only the current
    /// host's (www-insensitive, exact host) as display:none rules
    /// and re-adds its style element if the page removes it.
    static func hiddenElementsScript(
        selectorsByHost: [String: [String]]) -> String {
        let json = (try? JSONSerialization.data(
            withJSONObject: selectorsByHost))
            .flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
        return #"""
        (function() {
          var map = \#(json);
          var host = location.hostname.toLowerCase().replace(/^www\./, '');
          var selectors = map[host] || [];
          if (!selectors.length) return;
          function install() {
            if (document.getElementById('__skylark_hidden_items')) return;
            var style = document.createElement('style');
            style.id = '__skylark_hidden_items';
            (document.head || document.documentElement).appendChild(style);
            var sheet = style.sheet;
            if (!sheet) return;
            selectors.forEach(function(selector) {
              try {
                sheet.insertRule(
                  selector + ' { display: none !important; }',
                  sheet.cssRules.length);
              } catch (e) {}
            });
          }
          install();
          new MutationObserver(install).observe(
            document.documentElement, {childList: true, subtree: true});
        })();
        """#
    }

    /// 隐藏干扰项目 element picker, evaluated on demand from the
    /// page menu. Tap an element to outline it, then Hide: the
    /// element is hidden at once and a CSS selector for it is
    /// posted to `skylarkHideElement` so native can store it
    /// per-host. The picker stays active for more items until
    /// Done/Cancel. Banner strings arrive localized from native.
    static func hideDistractingItemsScript(
        tapText: String, hideText: String,
        cancelText: String, doneText: String) -> String {
        return #"""
        (function() {
          if (window.__skylarkHidePicker) return;
          window.__skylarkHidePicker = true;
          var tapText = \#(BrowserStore.jsString(tapText));
          var hideText = \#(BrowserStore.jsString(hideText));
          var cancelText = \#(BrowserStore.jsString(cancelText));
          var doneText = \#(BrowserStore.jsString(doneText));
          var selected = null;
          var savedOutline = '', savedOffset = '';

          var banner = document.createElement('div');
          banner.id = '__skylark_hide_banner';
          banner.style.cssText = 'position:fixed;left:12px;right:12px;' +
            'top:calc(env(safe-area-inset-top, 0px) + 12px);z-index:2147483647;' +
            'display:flex;align-items:center;gap:10px;padding:10px 14px;' +
            'border-radius:16px;background:rgba(28,28,30,0.92);color:#fff;' +
            'font:15px -apple-system,system-ui,sans-serif;' +
            'box-shadow:0 6px 24px rgba(0,0,0,0.35);';
          var label = document.createElement('span');
          label.textContent = tapText;
          label.style.cssText = 'flex:1;';
          banner.appendChild(label);
          function makeButton(text, primary, handler) {
            var button = document.createElement('button');
            button.textContent = text;
            button.style.cssText = 'border:0;border-radius:10px;' +
              'padding:7px 14px;font:600 15px -apple-system,system-ui,sans-serif;' +
              (primary ? 'background:#0a84ff;color:#fff;'
                       : 'background:rgba(255,255,255,0.18);color:#fff;');
            button.addEventListener('click', function(event) {
              event.preventDefault();
              event.stopPropagation();
              handler();
            }, true);
            banner.appendChild(button);
            return button;
          }
          var hideButton = makeButton(hideText, true, hideSelected);
          hideButton.style.display = 'none';
          makeButton(doneText, false, finish);
          makeButton(cancelText, false, finish);
          document.documentElement.appendChild(banner);

          function clearSelection() {
            if (selected) {
              selected.style.outline = savedOutline;
              selected.style.outlineOffset = savedOffset;
              selected = null;
            }
            hideButton.style.display = 'none';
            label.textContent = tapText;
          }
          function finish() {
            clearSelection();
            document.removeEventListener('click', onTap, true);
            banner.remove();
            window.__skylarkHidePicker = false;
          }
          function onTap(event) {
            if (banner.contains(event.target)) return;
            event.preventDefault();
            event.stopPropagation();
            var element = event.target;
            if (!element || element === document.documentElement ||
                element === document.body) return;
            clearSelection();
            selected = element;
            savedOutline = element.style.outline;
            savedOffset = element.style.outlineOffset;
            element.style.outline = '3px solid #0a84ff';
            element.style.outlineOffset = '-3px';
            hideButton.style.display = '';
          }
          document.addEventListener('click', onTap, true);

          function escapeIdent(value) {
            if (window.CSS && CSS.escape) return CSS.escape(value);
            return value.replace(/[^a-zA-Z0-9_-]/g, '\\$&');
          }
          function unique(selector) {
            try {
              return document.querySelectorAll(selector).length === 1;
            } catch (e) { return false; }
          }
          function selectorFor(element) {
            if (element.id) {
              var byID = '#' + escapeIdent(element.id);
              if (unique(byID)) return byID;
            }
            var parts = [];
            var node = element;
            while (node && node.nodeType === 1 &&
                   node !== document.documentElement && parts.length < 6) {
              var part = node.tagName.toLowerCase();
              var classes = Array.prototype.slice.call(node.classList || [])
                .filter(function(name) {
                  return /^[a-zA-Z_-][a-zA-Z0-9_-]*$/.test(name) &&
                         name.length <= 40;
                }).slice(0, 3);
              classes.forEach(function(name) {
                part += '.' + escapeIdent(name);
              });
              var parent = node.parentElement;
              if (parent) {
                var siblings = Array.prototype.filter.call(
                  parent.children,
                  function(child) { return child.tagName === node.tagName; });
                if (siblings.length > 1) {
                  part += ':nth-of-type(' +
                    (siblings.indexOf(node) + 1) + ')';
                }
              }
              parts.unshift(part);
              var candidate = parts.join(' > ');
              if (unique(candidate)) return candidate;
              node = parent;
            }
            return parts.join(' > ');
          }
          function hideSelected() {
            if (!selected) return;
            var element = selected;
            var selector = selectorFor(element);
            clearSelection();
            element.style.setProperty('display', 'none', 'important');
            try {
              window.webkit.messageHandlers.skylarkHideElement.postMessage({
                selector: selector
              });
            } catch (e) {}
          }
        })();
        """#
    }

    private static func wrappedUserscript(_ script: Userscript) -> String {
        // Installed scripts carry @match/@include glob patterns:
        // run only where a pattern matches the full URL.
        if let patterns = script.matches, !patterns.isEmpty {
            let regexes = patterns.map { pattern -> String in
                var regex = "^"
                for character in pattern {
                    switch character {
                    case "*": regex += ".*"
                    case "?": regex += "."
                    case ".", "+", "(", ")", "|", "^", "$", "{", "}",
                         "[", "]", "\\":
                        regex += "\\\(character)"
                    default: regex += String(character)
                    }
                }
                return BrowserStore.jsString(regex + "$")
            }.joined(separator: ",")
            return """
            (function() {
              var patterns = [\(regexes)];
              var matched = patterns.some(function(p) {
                try { return new RegExp(p).test(location.href); }
                catch (e) { return false; }
              });
              if (!matched) { return; }
              \(script.code)
            })();
            """
        }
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
            // Popup web views arrive pre-created (createWebViewWith)
            // with a store-retained coordinator; this view's
            // coordinator takes over observing, so release that one.
            context.coordinator.observe(existing)
            store.popupCoordinators[tab.id] = nil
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

        private var observedWebView: ObjectIdentifier?

        func observe(_ webView: WKWebView) {
            // makeUIView can run again for a live web view; KVO
            // must be installed once per coordinator.
            guard observedWebView != ObjectIdentifier(webView) else { return }
            observedWebView = ObjectIdentifier(webView)
            // Pull-to-refresh, native UIRefreshControl (Safari has no
            // reload button in the capsule). Installed once per web
            // view; the coordinator is the target, so re-observing a
            // popup web view re-points it at the live coordinator.
            if webView.scrollView.refreshControl == nil {
                webView.scrollView.refreshControl = UIRefreshControl()
            }
            webView.scrollView.refreshControl?.removeTarget(
                nil, action: nil, for: .valueChanged)
            webView.scrollView.refreshControl?.addTarget(
                self, action: #selector(pullToRefresh(_:)),
                for: .valueChanged)
            observations = [
                webView.observe(\.estimatedProgress, options: [.new]) { [weak self] view, _ in
                    Task { @MainActor in
                        self?.store?.updateTab(self?.tabID ?? UUID()) {
                            $0.progress = view.estimatedProgress
                            $0.isLoading = view.isLoading
                        }
                        if !view.isLoading {
                            view.scrollView.refreshControl?.endRefreshing()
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
                            // Never blank urlString on a nil URL
                            // (fresh popup web view): ContentView
                            // would flip the tab to the start page
                            // and unmount the loading web view.
                            if let url = view.url {
                                // New host: drop the old site's
                                // favicon until the new page's is
                                // captured on navigation finish.
                                if URL(string: $0.urlString)?.host != url.host {
                                    $0.faviconURLString = nil
                                }
                                $0.urlString = url.absoluteString
                            }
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
            // Userscript install: a main-frame (or new-tab) GET
            // navigation to a *.user.js URL opens the install sheet
            // instead of rendering/downloading the script. Subframe
            // loads are left alone.
            if UserscriptParser.isUserscriptURL(url),
               (navigationAction.request.httpMethod ?? "GET") == "GET",
               navigationAction.targetFrame == nil
                   || navigationAction.targetFrame?.isMainFrame == true {
                store.beginUserscriptInstall(url: url)
                decisionHandler(.cancel)
                return
            }
            // <a download> links: hand GET downloads to the background engine.
            if navigationAction.shouldPerformDownload, scheme.hasPrefix("http"),
               (navigationAction.request.httpMethod ?? "GET") == "GET" {
                DownloadManager.shared.startFromWebView(webView, url: url)
                decisionHandler(.cancel)
                return
            }
            // Per-site desktop override / global desktop default and
            // per-site content-blocking exception: re-apply UA,
            // content mode, scripts and rule lists before the load
            // when the destination site wants a different setup than
            // the page currently in the tab.
            if scheme.hasPrefix("http"),
               navigationAction.targetFrame?.isMainFrame == true,
               let tab = store.tabs.first(where: { $0.id == tabID }) {
                let desktop = store.effectiveDesktopMode(
                    host: url.host, tabDesktop: tab.desktopMode)
                let blockingChanged =
                    store.contentBlockingEnabled(forHost: url.host ?? "")
                    != store.contentBlockingEnabled(
                        forHost: webView.url?.host ?? "")
                if desktop != tab.desktopMode || blockingChanged {
                    WebViewConfigurator.apply(to: webView, tab: tab,
                                              store: store,
                                              hostOverride: url.host)
                }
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

        /// window.open / target=_blank: return a real, configured
        /// web view in a new tab. WebKit then loads the requested
        /// URL into it itself, and the opener keeps a working
        /// window handle (window.open() + location assignment, or
        /// document.write, work). Returning nil instead — the old
        /// behaviour — gave the page no handle and relied on a
        /// queued load in a tab whose urlString was still empty,
        /// which could flip back to the start page and strand a
        /// blank tab. Custom schemes never reach the system when
        /// app-redirect blocking is on.
        func webView(_ webView: WKWebView,
                     createWebViewWith configuration: WKWebViewConfiguration,
                     for navigationAction: WKNavigationAction,
                     windowFeatures: WKWindowFeatures) -> WKWebView? {
            guard let store else { return nil }
            // window.open() with no URL arrives as about:blank
            // (or no URL); the opener navigates it afterwards.
            let url = navigationAction.request.url
                ?? URL(string: "about:blank")!
            let scheme = (url.scheme ?? "").lowercased()
            if UserscriptParser.isUserscriptURL(url) {
                store.beginUserscriptInstall(url: url)
                return nil
            }
            guard ["http", "https", "about", "data", "blob", "file"]
                .contains(scheme) else {
                if !store.settings.blockAppRedirects {
                    UIApplication.shared.open(url)
                }
                return nil
            }
            if store.settings.blockPopups,
               navigationAction.navigationType != .linkActivated {
                store.showToast(String(localized: "Blocked popup"))
                return nil
            }
            let opener = store.tabs.first { $0.id == tabID }
            // No queued load: WebKit loads navigationAction.request
            // into the returned web view. urlString is still set up
            // front so the tab renders as a web page, not the start
            // page. The provided configuration carries the opener's
            // website data store (private tabs stay private) and
            // process pool, which the window handle depends on.
            let tab = store.addTab(private: opener?.isPrivate ?? false,
                                   url: url, queueLoad: false,
                                   desktopMode: opener?.desktopMode ?? false)
            configuration.allowsInlineMediaPlayback = true
            let popup = WKWebView(frame: .zero, configuration: configuration)
            popup.allowsBackForwardNavigationGestures = true
            popup.scrollView.contentInset.bottom = 72
            popup.scrollView.verticalScrollIndicatorInsets.bottom = 72
            WebViewConfigurator.apply(to: popup, tab: tab, store: store,
                                      hostOverride: url.host)
            let coordinator = Coordinator(tabID: tab.id, store: store)
            popup.navigationDelegate = coordinator
            popup.uiDelegate = coordinator
            coordinator.observe(popup)
            store.adoptPopup(webView: popup, coordinator: coordinator,
                             for: tab.id)
            return popup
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
            // Site decision first, then the iOS camera/microphone
            // authorization (requested if never asked). Grant only
            // when both allow it.
            Task { @MainActor in
                let allowed = await store.authorizePermission(
                    host: host, kind: kind)
                decisionHandler(allowed ? .grant : .deny)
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
                        Task { @MainActor in
                            store.openInNewTab(linkURL.absoluteString,
                                               private: isPrivate)
                        }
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
            guard let store,
                  store.settings.cosmeticFilteringEnabled,
                  let host = webView.url?.host,
                  store.contentBlockingEnabled(forHost: host),
                  let script = AdScripts.hostScript(forHost: host) else { return }
            webView.evaluateJavaScript(script, in: nil, in: .page) { _ in }
        }

        @objc func pullToRefresh(_ sender: UIRefreshControl) {
            guard let webView = store?.webViews[tabID], webView.url != nil
            else {
                sender.endRefreshing()
                return
            }
            webView.reload()
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            webView.scrollView.refreshControl?.endRefreshing()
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
            // Tab-overview preview + favicon for this page.
            store.captureTabSnapshot(for: tabID, afterDelay: true)
            captureFavicon(webView)
            // Autofill: offer saved credentials/card/address for this
            // host by evaluating the store-built fill script in the
            // page world.
            if store.settings.savePasswords || store.settings.autofillCards
                || store.settings.autofillAddresses,
               let host = webView.url?.host,
               let fillScript = store.autofillScript(forHost: host) {
                webView.evaluateJavaScript(fillScript, in: nil, in: .page) { _ in }
            }
        }

        /// Read the page-declared favicon (link rel=icon) for the
        /// tab overview; the card falls back to /favicon.ico when
        /// the page declares none.
        private func captureFavicon(_ webView: WKWebView) {
            let pageURL = webView.url
            webView.evaluateJavaScript(
                "(() => { const l = document.querySelector("
                + "'link[rel~="icon"],link[rel="shortcut icon"],"
                + "link[rel="apple-touch-icon"]');"
                + " return l ? l.href : ''; })()",
                in: nil, in: .page) { [weak self] result in
                guard let self,
                      case .success(let value) = result,
                      let href = value as? String, !href.isEmpty,
                      // Ignore a late answer from a previous page.
                      self.store?.webViews[self.tabID]?.url == pageURL
                else { return }
                self.store?.updateTab(self.tabID) {
                    $0.faviconURLString = href
                }
            }
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            webView.scrollView.refreshControl?.endRefreshing()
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
        // The requesting frame's origin, not the payload and not
        // necessarily the top page (iframes ask too).
        let frameHost = message.frameInfo.securityOrigin.host
        let host = frameHost.isEmpty
            ? (message.webView?.url?.host ?? "") : frameHost
        payload["host"] = host
        switch message.name {
        case "skylarkAutofill":
            store.handleAutofillMessage(payload)
        case "skylarkHideElement":
            // 隐藏干扰项目 picker result. Main frame only, and the
            // host comes from the frame origin (set above), never
            // from the payload.
            guard message.frameInfo.isMainFrame,
                  let selector = payload["selector"] as? String,
                  store.addHiddenSelector(selector, forHost: host),
                  let webView = message.webView,
                  let tab = store.tabs.first(where: {
                      store.webViews[$0.id] === webView
                  }) else { return }
            // Rebuild user scripts so the new selector is in the
            // cosmetic script for the next load of this host. The
            // picker already hid the element on the current page.
            WebViewConfigurator.apply(to: webView, tab: tab, store: store)
        case "skylarkPermission":
            guard let webView = message.webView else { return }
            switch payload["kind"] as? String {
            case "geolocation":
                guard let id = (payload["id"] as? NSNumber)?.intValue
                else { return }
                handleGeolocation(host: host, id: id, webView: webView,
                                  store: store)
            case "notifications":
                guard let id = (payload["id"] as? NSNumber)?.intValue
                else { return }
                Task { @MainActor in
                    let allowed = await store.authorizePermission(
                        host: host, kind: "notifications")
                    answerPermission(webView: webView, id: id,
                                     value: allowed ? "granted" : "denied")
                }
            case "genericPermission":
                guard let id = (payload["id"] as? NSNumber)?.intValue,
                      let queryKind = payload["queryKind"] as? String
                else { return }
                Task { @MainActor in
                    let allowed = await store.authorizePermission(
                        host: host, kind: queryKind)
                    webView.evaluateJavaScript(
                        "window.__skylarkGenericPermissionResult && window.__skylarkGenericPermissionResult(\(id), \(allowed));",
                        in: nil, in: .page) { _ in }
                }
            case "notificationShow":
                showNotification(host: host, payload: payload, store: store)
            case "permissionQuery":
                guard let id = (payload["id"] as? NSNumber)?.intValue,
                      let queryKind = payload["queryKind"] as? String
                else { return }
                Task { @MainActor in
                    let state = await permissionState(
                        host: host, kind: queryKind, store: store)
                    answerPermission(webView: webView, id: id, value: state)
                }
            default:
                break
            }
        default:
            break
        }
    }

    private func answerPermission(webView: WKWebView, id: Int, value: String) {
        webView.evaluateJavaScript(
            "window.__skylarkPermissionResult && window.__skylarkPermissionResult(\(id), '\(value)');",
            in: nil, in: .page) { _ in }
    }

    /// `navigator.permissions.query` state: a stored site deny or a
    /// denied system permission reads "denied"; both granted reads
    /// "granted"; anything not yet decided reads "prompt". Querying
    /// never prompts.
    private func permissionState(host: String, kind: String,
                                 store: BrowserStore) async -> String {
        let kind = SystemPermissionGate.normalizedKind(kind)
        let decision = store.effectiveDecision(host: host, kind: kind)
        if decision == "deny" {
            return "denied"
        }
        let system = await SystemPermissionGate.shared.systemState(for: kind)
        if system == "denied" { return "denied" }
        if system == "granted", decision == "allow" {
            return "granted"
        }
        return "prompt"
    }

    /// `new Notification(...)`: deliver a local notification only
    /// when the site decision and the system authorization both
    /// allow it right now. Never prompts from here.
    private func showNotification(host: String, payload: [String: Any],
                                  store: BrowserStore) {
        guard store.effectiveDecision(host: host, kind: "notifications")
                == "allow" else { return }
        let title = String(((payload["title"] as? String) ?? "").prefix(200))
        let body = String(((payload["body"] as? String) ?? "").prefix(1000))
        guard !title.isEmpty || !body.isEmpty else { return }
        Task { @MainActor in
            guard await SystemPermissionGate.shared
                    .systemState(for: "notifications") == "granted"
            else {
                store.showToast(String(localized: "Notifications are off for Skylark. Turn them on in Settings > Notifications > Skylark."))
                return
            }
            let content = UNMutableNotificationContent()
            content.title = title.isEmpty ? host : title
            content.body = body
            content.sound = .default
            let request = UNNotificationRequest(
                identifier: UUID().uuidString,
                content: content, trigger: nil)
            try? await UNUserNotificationCenter.current().add(request)
        }
    }

    private func handleGeolocation(host: String, id: Int,
                                   webView: WKWebView, store: BrowserStore) {
        Task { @MainActor in
            // Site decision, then iOS location authorization
            // (requested if never asked); only then fetch a fix.
            if await store.authorizePermission(host: host, kind: "location") {
                requestLocation(webView: webView, id: id)
            } else {
                answerGeolocation(webView: webView, id: id, errorCode: 1)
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
            in: nil, in: .page) { _ in }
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
                in: nil, in: .page) { _ in }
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
