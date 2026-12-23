import Foundation

/// Document-start privacy scripts, composed per Settings toggles and
/// injected in the page content world (see WebViewConfigurator) so the
/// overrides are visible to page JS. Tracker *blocking* itself is done
/// by the privacy filter categories in AdBlock; these scripts cover
/// what a content rule list cannot express.
enum PrivacyScripts {

    /// Combined document-start script for the enabled privacy toggles,
    /// or nil when none apply.
    @MainActor
    static func documentStartScript(settings: Settings) -> String? {
        var parts: [String] = []
        if settings.stripTrackingParams {
            parts.append(stripTrackingParamsScript)
        }
        if settings.blockFingerprinting {
            parts.append(fingerprintScript)
        }
        if settings.hideSearchQueries {
            parts.append(referrerScript)
        }
        if settings.askNotToTrack || settings.doNotTrack {
            parts.append(doNotTrackScript)
        }
        guard !parts.isEmpty else { return nil }
        return parts.joined(separator: "\n")
    }

    /// Login/card/address form detection for autofill save offers.
    /// Posts `{type, host, ...}` dictionaries to the
    /// `skylarkAutofill` script message handler; the native side
    /// decides whether to offer saving. Included only when the
    /// corresponding Settings toggles allow it.
    static let autofillDetectionScript = #"""
    (function() {
      if (window.__skylarkAutofill) return;
      window.__skylarkAutofill = true;
      function post(payload) {
        try {
          payload.host = location.hostname.toLowerCase();
          window.webkit.messageHandlers.skylarkAutofill.postMessage(payload);
        } catch (e) {}
      }
      function fieldKind(el) {
        if (!el || el.tagName !== 'INPUT') return null;
        var auto = (el.getAttribute('autocomplete') || '').toLowerCase();
        var type = (el.type || '').toLowerCase();
        var name = ((el.name || '') + ' ' + (el.id || '')).toLowerCase();
        if (type === 'password' || auto.indexOf('current-password') !== -1 ||
            auto.indexOf('new-password') !== -1) return 'password';
        if (auto.indexOf('cc-number') !== -1) return 'cardNumber';
        if (auto.indexOf('cc-exp') !== -1) return 'cardExpiry';
        if (auto.indexOf('cc-name') !== -1) return 'cardName';
        if (auto.indexOf('street-address') !== -1 || auto.indexOf('address-line') !== -1) return 'address';
        if (auto.indexOf('postal-code') !== -1) return 'postalCode';
        if (auto.indexOf('username') !== -1 || auto.indexOf('email') !== -1 ||
            type === 'email') return 'username';
        if (/card|ccnum|credit/.test(name) && /num|no/.test(name)) return 'cardNumber';
        return null;
      }
      function collect(scope) {
        var found = {};
        var inputs = scope.querySelectorAll('input');
        inputs.forEach(function(el) {
          var kind = fieldKind(el);
          if (kind && el.value && !found[kind]) found[kind] = el.value;
          if (kind === 'username' && el.value) found.username = el.value;
        });
        // Username often has no autocomplete: take the text/email field
        // immediately before the password field in the same form.
        if (found.password && !found.username) {
          var list = Array.prototype.slice.call(inputs);
          for (var i = 0; i < list.length; i++) {
            if ((list[i].type || '').toLowerCase() === 'password') {
              for (var j = i - 1; j >= 0; j--) {
                var t = (list[j].type || 'text').toLowerCase();
                if ((t === 'text' || t === 'email' || t === 'tel') && list[j].value) {
                  found.username = list[j].value;
                  break;
                }
              }
              break;
            }
          }
        }
        return found;
      }
      function report(scope) {
        try {
          var found = collect(scope || document);
          if (found.password) {
            post({ type: 'login', username: found.username || '',
                   password: found.password });
          }
          if (found.cardNumber) {
            post({ type: 'card', number: found.cardNumber,
                   expiry: found.cardExpiry || '', name: found.cardName || '' });
          }
          if (found.address) {
            post({ type: 'address', address: found.address,
                   postalCode: found.postalCode || '', name: found.cardName || '' });
          }
        } catch (e) {}
      }
      document.addEventListener('submit', function(event) {
        report(event.target);
      }, true);
      // SPA logins often submit via button click + fetch, with no form
      // submit event. Report on click of a submit-looking button too;
      // the native side dedupes identical offers.
      document.addEventListener('click', function(event) {
        try {
          var node = event.target;
          while (node && node.tagName !== 'BUTTON' && node.tagName !== 'INPUT') {
            node = node.parentElement;
          }
          if (!node) return;
          var type = (node.type || '').toLowerCase();
          var label = ((node.textContent || '') + ' ' + (node.value || '')).toLowerCase();
          if (type === 'submit' || /sign in|log in|login|continue|pay|checkout|place order/.test(label)) {
            var form = node.form || document;
            // Read values before the page clears them.
            report(form);
          }
        } catch (e) {}
      }, true);
      document.addEventListener('focusin', function(event) {
        try {
          var kind = fieldKind(event.target);
          if (kind === 'password' || kind === 'cardNumber' || kind === 'address') {
            post({ type: 'focus', kind: kind });
          }
        } catch (e) {}
      }, true);
    })();
    """#

    /// Remove tracking query parameters (utm_*, fbclid, gclid, …) from
    /// the landing URL (history.replaceState, no reload), from SPA
    /// pushState/replaceState URLs, and from outbound link targets.
    private static let stripTrackingParamsScript = #"""
    (function() {
      if (window.__skylarkStripParams) return;
      window.__skylarkStripParams = true;
      var exact = {};
      ['fbclid','gclid','dclid','gbraid','wbraid','msclkid','mc_eid','mc_cid',
       'igshid','_hsenc','_hsmi','vero_id','ref_src','spm','scm','yclid',
       'twclid','ttclid','li_fat_id','rb_clickid','s_cid','_ga','_gl',
       'gad_source','srsltid','mkt_tok','trk','trkCampaign','pk_campaign',
       'pk_kwd','matomo_campaign','hsa_acc','hsa_cam','hsa_grp','hsa_ad',
       'hsa_src','hsa_tgt','hsa_kw','hsa_mt','hsa_net','hsa_ver','__s',
       'oly_anon_id','oly_enc_id','rb_clickid','s_kwcid','ef_id','gclsrc',
       'dclid','zanpid','awc','irclickid','irgwc','clickid','campaignid'
      ].forEach(function(name) { exact[name] = true; });
      function isTracking(name) {
        var lower = name.toLowerCase();
        return exact[lower] === true ||
          lower.indexOf('utm_') === 0 || lower.indexOf('mtm_') === 0 ||
          lower.indexOf('pk_') === 0 || lower.indexOf('hsa_') === 0 ||
          lower.indexOf('matomo_') === 0;
      }
      function cleaned(urlString) {
        try {
          var url = new URL(urlString, location.href);
          if (url.protocol !== 'http:' && url.protocol !== 'https:') return null;
          var changed = false;
          var names = [];
          url.searchParams.forEach(function(value, name) { names.push(name); });
          names.forEach(function(name) {
            if (isTracking(name)) { url.searchParams.delete(name); changed = true; }
          });
          return changed ? url.toString() : null;
        } catch (e) { return null; }
      }
      // Clean the landing URL without a reload or a history entry.
      try {
        var here = cleaned(location.href);
        if (here) history.replaceState(history.state, '', here);
      } catch (e) {}
      // Clean URLs the page itself pushes (SPA routers echo tracking params).
      ['pushState', 'replaceState'].forEach(function(method) {
        try {
          var orig = history[method].bind(history);
          history[method] = function(state, title, url) {
            if (url) {
              var clean = cleaned(String(url));
              if (clean) url = clean;
            }
            return orig(state, title, url);
          };
        } catch (e) {}
      });
      // Clean outbound link targets at click time (capture, before the
      // page's own handlers read href).
      document.addEventListener('click', function(event) {
        try {
          var node = event.target;
          while (node && node.tagName !== 'A') node = node.parentElement;
          if (node && node.href) {
            var clean = cleaned(node.href);
            if (clean) node.href = clean;
          }
        } catch (e) {}
      }, true);
    })();
    """#

    /// Canvas/audio readback noise plus hardwareConcurrency/deviceMemory
    /// spoofing. Noise is stable within a page load so repeated reads
    /// agree; it only perturbs fingerprint readbacks, not rendering.
    private static let fingerprintScript = #"""
    (function() {
      if (window.__skylarkFingerprint) return;
      window.__skylarkFingerprint = true;
      // Per-page stable seed: repeated reads agree with each other, but the
      // values differ from the device's true fingerprint.
      var seed = Math.floor(Math.random() * 0xffffffff);
      function noiseAt(index) {
        var x = (seed ^ (index * 2654435761)) >>> 0;
        x ^= x << 13; x ^= x >>> 17; x ^= x << 5;
        return ((x >>> 0) % 3) - 1; // -1, 0 or 1
      }
      try {
        var proto = HTMLCanvasElement.prototype;
        var origToDataURL = proto.toDataURL;
        proto.toDataURL = function() {
          try {
            if (this.width > 0 && this.height > 0 && this.width * this.height <= 4000000) {
              var clone = document.createElement('canvas');
              clone.width = this.width; clone.height = this.height;
              var ctx = clone.getContext('2d');
              ctx.drawImage(this, 0, 0);
              var image = ctx.getImageData(0, 0, clone.width, clone.height);
              var data = image.data;
              for (var i = 0; i < data.length; i += 997 * 4) {
                data[i] = Math.max(0, Math.min(255, data[i] + noiseAt(i)));
              }
              ctx.putImageData(image, 0, 0);
              return origToDataURL.apply(clone, arguments);
            }
          } catch (e) {}
          return origToDataURL.apply(this, arguments);
        };
        if (proto.toBlob) {
          var origToBlob = proto.toBlob;
          proto.toBlob = function(callback, type, quality) {
            try {
              var url = this.toDataURL(type, quality);
              var parts = url.split(',');
              var binary = atob(parts[1] || '');
              var bytes = new Uint8Array(binary.length);
              for (var i = 0; i < binary.length; i++) bytes[i] = binary.charCodeAt(i);
              callback(new Blob([bytes], { type: type || 'image/png' }));
              return;
            } catch (e) {}
            return origToBlob.apply(this, arguments);
          };
        }
        var ctxProto = CanvasRenderingContext2D.prototype;
        var origGetImageData = ctxProto.getImageData;
        ctxProto.getImageData = function() {
          var image = origGetImageData.apply(this, arguments);
          try {
            var data = image.data;
            for (var i = 0; i < data.length; i += 997 * 4) {
              data[i] = Math.max(0, Math.min(255, data[i] + noiseAt(i)));
            }
          } catch (e) {}
          return image;
        };
      } catch (e) {}
      try {
        if (window.AnalyserNode) {
          var aProto = AnalyserNode.prototype;
          if (aProto.getFloatFrequencyData) {
            var origFloat = aProto.getFloatFrequencyData;
            aProto.getFloatFrequencyData = function(array) {
              origFloat.apply(this, arguments);
              for (var i = 0; i < array.length; i += 16) {
                array[i] += noiseAt(i) * 0.0001;
              }
            };
          }
          if (aProto.getByteFrequencyData) {
            var origByte = aProto.getByteFrequencyData;
            aProto.getByteFrequencyData = function(array) {
              origByte.apply(this, arguments);
              for (var i = 0; i < array.length; i += 16) {
                array[i] = Math.max(0, Math.min(255, array[i] + noiseAt(i)));
              }
            };
          }
        }
        if (window.AudioBuffer && AudioBuffer.prototype.getChannelData) {
          var origChannel = AudioBuffer.prototype.getChannelData;
          AudioBuffer.prototype.getChannelData = function() {
            var data = origChannel.apply(this, arguments);
            try {
              // Copy so the page's own audio is not audibly altered.
              var copy = new Float32Array(data);
              for (var i = 0; i < copy.length; i += 4096) {
                copy[i] += noiseAt(i) * 0.0000001;
              }
              return copy;
            } catch (e) { return data; }
          };
        }
      } catch (e) {}
      try {
        Object.defineProperty(Navigator.prototype, 'hardwareConcurrency', {
          configurable: true, get: function() { return 4; }
        });
      } catch (e) {}
      try {
        Object.defineProperty(Navigator.prototype, 'deviceMemory', {
          configurable: true, get: function() { return 4; }
        });
      } catch (e) {}
    })();
    """#

    /// Hide search queries from destination sites: referrer policy
    /// `origin` (scheme+host only) via meta tag and per-link
    /// rel=noreferrer / referrerPolicy at click time.
    private static let referrerScript = #"""
    (function() {
      if (window.__skylarkReferrer) return;
      window.__skylarkReferrer = true;
      function applyMeta() {
        try {
          var meta = document.querySelector('meta[name="referrer"]');
          if (!meta) {
            meta = document.createElement('meta');
            meta.setAttribute('name', 'referrer');
            (document.head || document.documentElement).appendChild(meta);
          }
          // 'origin' sends scheme+host only: no path, no search query.
          meta.setAttribute('content', 'origin');
        } catch (e) {}
      }
      applyMeta();
      if (document.readyState === 'loading') {
        document.addEventListener('DOMContentLoaded', applyMeta, { once: true });
      }
      document.addEventListener('click', function(event) {
        try {
          var node = event.target;
          while (node && node.tagName !== 'A') node = node.parentElement;
          if (node) {
            node.setAttribute('rel', ((node.getAttribute('rel') || '') + ' noreferrer').trim());
            try { node.referrerPolicy = 'origin'; } catch (e) {}
          }
        } catch (e) {}
      }, true);
    })();
    """#

    /// Do Not Track / Global Privacy Control signals:
    /// navigator.doNotTrack, navigator.globalPrivacyControl, and
    /// DNT/Sec-GPC headers on fetch/XHR (best effort — Sec-GPC is a
    /// forbidden header name for page JS in some engines).
    private static let doNotTrackScript = #"""
    (function() {
      if (window.__skylarkDNT) return;
      window.__skylarkDNT = true;
      try {
        Object.defineProperty(Navigator.prototype, 'doNotTrack', {
          configurable: true, get: function() { return '1'; }
        });
      } catch (e) {}
      try {
        Object.defineProperty(Navigator.prototype, 'globalPrivacyControl', {
          configurable: true, get: function() { return true; }
        });
      } catch (e) {}
      function addHeaders(headers) {
        try { headers.set('DNT', '1'); } catch (e) {}
        // Sec-GPC is a forbidden header name for page JS in some engines;
        // setting it is best-effort and silently dropped where forbidden.
        try { headers.set('Sec-GPC', '1'); } catch (e) {}
        return headers;
      }
      try {
        if (window.fetch) {
          var origFetch = window.fetch;
          window.fetch = function(input, init) {
            try {
              if (typeof input === 'string' || input instanceof URL) {
                var nextInit = Object.assign({}, init);
                nextInit.headers = addHeaders(new Headers(nextInit.headers || {}));
                return origFetch.call(window, input, nextInit);
              }
              if (input && typeof input === 'object' && input.headers) {
                var headers = addHeaders(new Headers(input.headers));
                return origFetch.call(window, new Request(input, { headers: headers }));
              }
            } catch (e) {}
            return origFetch.apply(window, arguments);
          };
        }
      } catch (e) {}
      try {
        var proto = window.XMLHttpRequest && XMLHttpRequest.prototype;
        if (proto) {
          var origOpen = proto.open;
          proto.open = function() {
            var result = origOpen.apply(this, arguments);
            try { this.setRequestHeader('DNT', '1'); } catch (e) {}
            try { this.setRequestHeader('Sec-GPC', '1'); } catch (e) {}
            return result;
          };
        }
      } catch (e) {}
    })();
    """#
}
