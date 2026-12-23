# Skylark

A lightweight iOS browser. SwiftUI + WKWebView, iOS 17+, no account, no sync,
no news feed — just browsing. Native iOS interface throughout: Liquid Glass
surfaces on iOS 26+ (floating glass address bar, glass buttons/tiles),
native materials and grouped lists/forms on iOS 17–25.

## Features

- Safari-style interface, because muscle memory matters: floating capsule
  address bar showing only the domain (tap to edit the full URL, selected),
  back button on the left, tabs button on the right, menu button inside the
  capsule's left edge, swipe the capsule sideways to switch tabs, edge
  swipe back/forward, grid tab overview, bottom find-in-page bar, and a
  menu sheet that shows every action at once without scrolling
- Multi-tab browsing (including private tabs with a non-persistent data store),
  omnibox with Google / Bing / DuckDuckGo / Baidu and search suggestions
  (history/bookmark matches first, then the engine's suggestions; never
  fetched in private tabs, can be turned off in Settings)
- History and bookmarks (persisted on device)
- **Background + segmented downloads**: downloads run on a background
  `URLSession`, so they keep going while Skylark is suspended or terminated
  and iOS relaunches the app to deliver completion. Files over 5 MB from
  servers that support `Accept-Ranges` are split into parallel segments
  (Settings > Downloads: toggle + 1–16 connections, default 4; probed via
  HEAD / `Range: bytes=0-0`), each segment a background task landing in a
  `.part` file, merged at offsets via FileHandle with total-size
  verification. Per-segment state (including resume data) is persisted, so
  pause/resume/retry survive relaunches. Progress, speed and ETA show in
  the downloads list and in a **Live Activity** (Lock Screen + Dynamic
  Island) via the bundled SkylarkWidgets extension. POST/blob/data
  downloads cannot move to URLSession and stay on `WKDownload`
  (foreground only). Cookies/UA/Referer are forwarded from the web view at
  start time; cookies rotated later are not tracked.
  - Why not aria2: it is GPL-licensed and large, and its daemon model
    fights iOS background limits. A native Range-segment engine on
    background URLSession gets the same speed benefit for range-capable
    servers without the size, license, or lifecycle problems.
  - Sideloading note: Live Activities need no special entitlement beyond
    `NSSupportsLiveActivities` in Info.plist, so they survive SideStore /
    Feather re-signing as long as the widget extension is signed with the
    app (free-account signing covers app extensions). If Live Activities
    are disabled in iOS Settings, downloads still run in the background
    and progress shows in-app.
- Desktop-site toggle per tab, find in page
- **Custom User-Agent**: Safari (iOS/macOS), Chrome (desktop/Android) presets
  or free-text, applied via `WKWebView.customUserAgent`
- **Disable WebRTC** (see limitations)
- **Block app redirects** (default on): custom URL schemes are cancelled,
  page-JS attempts (`window.open`, `location.assign`, custom-scheme links
  and forms) are stopped in-page, and tapped https links are re-issued as
  programmatic loads so iOS universal-link routing cannot hand them to an
  installed app
- **Content blocking** (default on, Based on AdGuard): category filter
  lists (AdGuard Base + Mobile + EasyList, Tracking Protection + URL
  Tracking, Annoyances, malicious-URL blocklist, language-specific lists)
  merged and auto-updated when stale; domain rules capped at 50,000.
  Diagnostics (rule counts, last update) show in Settings > Content
  Blocking. Layers,
  extension-style, all injected at document start in every frame:
  - domain rules (`||domain^`) converted to a batched `WKContentRuleList`
  - **cosmetic filtering**: `##selector` / `domain##selector` rules
    (with `#@#` exceptions) injected as CSS, plus curated selectors for
    common social/video sites
  - **JSON ad-field pruning**: ad placements/player-ads/enforcement fields
    are stripped from `JSON.parse`, fetch and XHR JSON responses and from
    player-data globals before page code reads them
  - **in-stream video ad handling**: auto-clicks skip, mutes +
    fast-forwards + seeks unskippable ads, hides overlays/companions,
    removes feed ad slots, restores mute/rate after
  - **scriptlet subset**: `#$#//scriptlet(...)` for abort-on-property-read/
    write, set-constant, prevent-setTimeout/setInterval, remove-attr,
    remove-class, json-prune (incl. fetch/XHR variants); unsupported
    scriptlets are logged and ignored
- **Userscripts**: name, host match, document-start/end injection
- **AI panel**: bring your own OpenAI-compatible providers (Settings > AI
  Model Services): multiple providers, each with base URL, multiple API
  keys (Keychain, individually enable/disable), model check and connection
  test; summarize the page, ask about it, or translate the selection/page
- **Import / export** (Settings > History & Website Data, via Files):
  Safari browsing-data format. Export produces
  `Skylark 浏览器导出_yyyy-MM-dd.zip` (same-day duplicates get ` 2`, ` 3`…)
  containing the selected `书签.html` (Netscape Bookmark HTML),
  `历史记录.json` (Safari history schema with microsecond timestamps and
  visit counts), `密码.csv` (`Title,URL,Username,Password,Notes,OTPAuth`)
  and `付款卡.json` (Safari payment-cards schema). Exporting passwords or
  cards requires Face ID; the file is unencrypted, like Safari's. Import
  accepts a Safari ZIP (Chinese or English inner names) or the individual
  files, merging and deduping. A versioned JSON backup (bookmarks, history,
  userscripts, settings; never passwords/cards/API keys) is also supported.
- **AutoFill vault**: saved passwords (offered on sign-in, filled on later
  visits), credit cards and addresses, all in the Keychain; revealing or
  filling a card requires Face ID
- **Privacy**: per-site website permissions, pop-up blocking, content
  blocking categories based on AdGuard (ads, privacy, security, search
  ads/self-promotion, phishing/malware, language-specific lists), tracking
  protection (tracker blocking, URL tracking-parameter stripping,
  fingerprinting noise, hidden search queries, GPC/Do Not Track),
  cross-site tracking prevention, optional Face ID for private browsing,
  and secure DNS (DoH) — note iOS does not let apps replace the system
  resolver for web pages, so DoH warms/checks names ahead of navigation
  and suggestions while pages still resolve through the system

## Limitations (honest)

- **WebRTC**: `WKWebView` has no native WebRTC switch. Skylark injects a
  document-start script that removes `RTCPeerConnection` and friends and
  rejects `getUserMedia`, which stops WebRTC IP leakage from normal page JS.
  It is a page-level block, not an engine-level one.
- **App redirects**: custom schemes and universal links are blocked as
  described above. A site that navigates via a form POST to an app-claimed
  URL, or a link opened from another app, can still leave the browser.
- **Ad blocking**: stronger than domain rules alone, still not equivalent
  to the full AdGuard/uBlock extension. Extended-CSS rules (`:has-text`,
  `:contains`, `:xpath`, `:style`, …) and most scriptlets are unsupported;
  there is no `webRequest`-style dynamic filtering. Host-specific cosmetic
- **Video sites**: ads are increasingly server-side inserted and large
  video sites actively fight ad blockers (including enforcement popups).
  Pruning / skipping / fast-forwarding is an arms race and may break or
  stop working at any time; if playback misbehaves, turn ad blocking off
  in Settings.
- **Twitch**: ads are server-side inserted (SSAI) into the stream itself
  and cannot be removed by page-level filtering; only surrounding page
  chrome can be hidden. The same applies to other SSAI services.

## Build

```sh
brew install xcodegen
xcodegen generate
open Skylark.xcodeproj
```

CI: `codemagic.yaml` builds an unsigned IPA on Codemagic (mac_mini_m2) for
sideloading via SideStore/Feather.

Bundle ID: `com.nova-studio172.skylark`

## Credits

- [AdGuard](https://github.com/AdguardTeam/AdguardFilters) — filter list
  format and rules. AdGuard filters are licensed under GPL-3.0 / LGPL-3.0;
  the bundled subset in `Skylark/Resources/filters.txt` is a curated list of
  common ad/tracker domains in AdGuard syntax. Thank you to the AdGuard team.
- No third-party libraries are used; the app is pure SwiftUI + WebKit.
