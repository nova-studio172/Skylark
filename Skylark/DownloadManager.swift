import ActivityKit
import Foundation
import WebKit

/// Background + segmented downloads with a Live Activity per download.
///
/// Engine: own implementation, deliberately not aria2. aria2 is GPL and
/// large, and its daemon model fights iOS background limits; a native
/// Range-segment engine on background `URLSession` gets the same speed
/// benefit for the common case (servers with Accept-Ranges) while the
/// system keeps transfers alive when Skylark is suspended/terminated.
///
/// How it works:
/// - Probe (HEAD, falling back to `Range: bytes=0-0`) for content length
///   and Accept-Ranges. Files over 5 MB with range support split into
///   N segments (Settings, 1–16, default 4); each segment is a background
///   download task with a Range header, landing in its own `.part` file.
///   When all segments finish they are merged at their offsets via
///   FileHandle and the total size is verified.
/// - No range support / small file / segmented off: single background task.
/// - POST/blob/data downloads cannot move to URLSession and stay on
///   WKDownload (foreground only).
/// - Cookies/UA/Referer are forwarded from the web view at start time and
///   persisted with the item so segment retries/resumes after relaunch can
///   re-issue Range requests. Cookies rotated later are not tracked.
@MainActor
final class DownloadManager: NSObject {
    static let shared = DownloadManager()
    static let sessionIdentifier = "com.nova-studio172.skylark.background-downloads"
    static let segmentedThreshold: Int64 = 5 * 1024 * 1024

    private weak var store: BrowserStore?
    private var session: URLSession!
    /// Key: "<itemUUID>" (single) or "<itemUUID>#<segmentIndex>".
    private var tasks: [String: URLSessionDownloadTask] = [:]
    /// Segment bytes already on disk when the current task launched.
    private var taskBaseBytes: [String: Int64] = [:]
    private var activities: [UUID: Activity<DownloadActivityAttributes>] = [:]
    private var pausingIDs: Set<UUID> = []
    private var cancellingIDs: Set<UUID> = []
    private var lastPersist: [UUID: Date] = [:]
    private var lastActivityUpdate: [UUID: Date] = [:]
    private var speedSamples: [UUID: (date: Date, bytes: Int64, speed: Double)] = [:]

    var backgroundCompletionHandler: (() -> Void)?

    private override init() {
        super.init()
        let config = URLSessionConfiguration.background(withIdentifier: Self.sessionIdentifier)
        config.sessionSendsLaunchEvents = true
        config.isDiscretionary = false
        config.allowsCellularAccess = true
        config.httpMaximumConnectionsPerHost = 16
        session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
    }

    func activate() {}

    func attach(store: BrowserStore) {
        self.store = store
        reconcile()
    }

    // MARK: - Starting

    @discardableResult
    func start(url: URL, suggestedFilename: String? = nil,
               cookies: [HTTPCookie] = [], userAgent: String? = nil,
               referer: String? = nil) -> DownloadItem {
        start(request: URLRequest(url: url), suggestedFilename: suggestedFilename,
              cookies: cookies, userAgent: userAgent, referer: referer)
    }

    @discardableResult
    func start(request: URLRequest, suggestedFilename: String? = nil,
               cookies: [HTTPCookie] = [], userAgent: String? = nil,
               referer: String? = nil) -> DownloadItem {
        var request = request
        if let url = request.url {
            applyHeaders(to: &request, url: url, cookies: cookies,
                         userAgent: userAgent, referer: referer)
        }
        let name = Self.sanitizedFilename(suggestedFilename
            ?? request.url?.lastPathComponent ?? "download")
        let destination = Self.uniqueDestination(fileName: name)
        var headers: [String: String] = [:]
        for field in ["Cookie", "User-Agent", "Referer"] {
            if let value = request.value(forHTTPHeaderField: field) {
                headers[field] = value
            }
        }
        let item = DownloadItem(fileName: destination.lastPathComponent,
                                filePath: destination.path,
                                sourceURL: request.url?.absoluteString ?? "",
                                date: Date(),
                                state: "downloading",
                                progress: nil, bytesWritten: 0, totalBytes: nil,
                                requestHeaders: headers.isEmpty ? nil : headers)
        store?.addDownload(item)
        startActivity(for: item)
        store?.showToast(String(localized: "Downloading") + " \(item.fileName)")
        Task { @MainActor in
            await self.probeAndBegin(itemID: item.id, request: request)
        }
        return item
    }

    func startFromWebView(_ webView: WKWebView, url: URL, suggestedFilename: String? = nil) {
        let referer = webView.url?.absoluteString
        Task { @MainActor in
            let cookies = await webView.configuration.websiteDataStore
                .httpCookieStore.allCookies()
            var ua = webView.customUserAgent
            if ua == nil {
                ua = try? await webView.evaluateJavaScript("navigator.userAgent") as? String
            }
            start(url: url, suggestedFilename: suggestedFilename,
                  cookies: cookies, userAgent: ua, referer: referer)
        }
    }

    private func applyHeaders(to request: inout URLRequest, url: URL,
                              cookies: [HTTPCookie], userAgent: String?, referer: String?) {
        let matching = cookies.filter { cookie in
            let domain = cookie.domain.hasPrefix(".") ? String(cookie.domain.dropFirst()) : cookie.domain
            guard let host = url.host else { return false }
            guard host == domain || host.hasSuffix("." + domain) else { return false }
            if cookie.isSecure && url.scheme != "https" { return false }
            return true
        }
        if !matching.isEmpty, request.value(forHTTPHeaderField: "Cookie") == nil {
            request.setValue(matching.map { "\($0.name)=\($0.value)" }.joined(separator: "; "),
                             forHTTPHeaderField: "Cookie")
        }
        if let userAgent, request.value(forHTTPHeaderField: "User-Agent") == nil {
            request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        }
        if let referer, request.value(forHTTPHeaderField: "Referer") == nil {
            request.setValue(referer, forHTTPHeaderField: "Referer")
        }
    }

    // MARK: - Probe + segmented begin

    private func probeAndBegin(itemID: UUID, request: URLRequest) async {
        guard let item = item(for: itemID), item.effectiveState == "downloading" else { return }
        let segmentedWanted = (store?.settings.segmentedDownloadsEnabled ?? true)
            && (store?.settings.downloadConnections ?? 4) > 1
        var total: Int64?
        var acceptRanges = false
        var suggestedName: String?

        if segmentedWanted, let url = request.url {
            var head = URLRequest(url: url)
            head.httpMethod = "HEAD"
            for (field, value) in item.requestHeaders ?? [:] {
                head.setValue(value, forHTTPHeaderField: field)
            }
            if let (_, response) = try? await URLSession.shared.data(for: head),
               let http = response as? HTTPURLResponse, http.statusCode < 400 {
                if http.expectedContentLength > 0 { total = http.expectedContentLength }
                acceptRanges = (http.value(forHTTPHeaderField: "Accept-Ranges") ?? "")
                    .lowercased().contains("bytes")
                suggestedName = Self.filename(fromContentDisposition:
                    http.value(forHTTPHeaderField: "Content-Disposition"))
            }
            if total == nil || !acceptRanges {
                // HEAD unhelpful (many CDNs): probe with Range 0-0.
                var probe = URLRequest(url: url)
                probe.setValue("bytes=0-0", forHTTPHeaderField: "Range")
                for (field, value) in item.requestHeaders ?? [:] {
                    probe.setValue(value, forHTTPHeaderField: field)
                }
                if let (bytes, response) = try? await URLSession.shared.bytes(for: probe),
                   let http = response as? HTTPURLResponse {
                    if http.statusCode == 206,
                       let range = http.value(forHTTPHeaderField: "Content-Range"),
                       let totalPart = range.split(separator: "/").last,
                       let parsed = Int64(totalPart) {
                        total = parsed
                        acceptRanges = true
                    }
                    suggestedName = suggestedName ?? Self.filename(
                        fromContentDisposition: http.value(forHTTPHeaderField: "Content-Disposition"))
                    // Stop after headers/first byte; do not pull the body.
                    var iterator = bytes.makeAsyncIterator()
                    _ = try? await iterator.next()
                }
            }
        }

        guard let current = self.item(for: itemID), current.effectiveState == "downloading" else { return }
        if let suggestedName, suggestedName != current.fileName,
           !FileManager.default.fileExists(atPath: current.filePath) {
            let dest = Self.uniqueDestination(fileName: Self.sanitizedFilename(suggestedName))
            mutate(itemID) { $0.fileName = dest.lastPathComponent; $0.filePath = dest.path }
        }
        if let total {
            mutate(itemID) { $0.totalBytes = total }
        }

        let connections = store?.settings.downloadConnections ?? 4
        if segmentedWanted, acceptRanges, let total, total > Self.segmentedThreshold {
            beginSegmented(itemID: itemID, total: total, connections: connections)
        } else {
            beginSingle(itemID: itemID, request: request)
        }
    }

    private func beginSingle(itemID: UUID, request: URLRequest) {
        let task = session.downloadTask(with: request)
        task.taskDescription = itemID.uuidString
        tasks[itemID.uuidString] = task
        taskBaseBytes[itemID.uuidString] = 0
        task.resume()
    }

    private func beginSegmented(itemID: UUID, total: Int64, connections: Int) {
        let count = max(1, min(connections, Int(total / (1024 * 1024))))
        let segmentLength = total / Int64(count)
        var segments: [DownloadSegment] = []
        for index in 0..<count {
            let start = Int64(index) * segmentLength
            let end = index == count - 1 ? total - 1 : start + segmentLength - 1
            segments.append(DownloadSegment(index: index, start: start, end: end))
        }
        mutate(itemID) { $0.segments = segments; $0.totalBytes = total }
        for segment in segments {
            launchSegment(itemID: itemID, segment: segment)
        }
    }

    private func launchSegment(itemID: UUID, segment: DownloadSegment) {
        guard let item = item(for: itemID), let url = URL(string: item.sourceURL) else { return }
        let key = "\(itemID.uuidString)#\(segment.index)"
        let task: URLSessionDownloadTask
        if let data = segment.resumeData {
            task = session.downloadTask(withResumeData: data)
        } else {
            var request = URLRequest(url: url)
            for (field, value) in item.requestHeaders ?? [:] {
                request.setValue(value, forHTTPHeaderField: field)
            }
            let from = segment.start + segment.bytesWritten
            request.setValue("bytes=\(from)-\(segment.end)", forHTTPHeaderField: "Range")
            task = session.downloadTask(with: request)
        }
        task.taskDescription = key
        tasks[key] = task
        taskBaseBytes[key] = segment.bytesWritten
        mutate(itemID) { item in
            if let i = item.segments?.firstIndex(where: { $0.index == segment.index }) {
                item.segments?[i].state = "downloading"
                item.segments?[i].resumeData = nil
            }
        }
        task.resume()
    }

    nonisolated static func filename(fromContentDisposition disposition: String?) -> String? {
        guard let disposition else { return nil }
        for part in disposition.split(separator: ";") {
            let trimmed = part.trimmingCharacters(in: .whitespaces)
            if trimmed.lowercased().hasPrefix("filename*=") {
                let value = String(trimmed.dropFirst("filename*=".count))
                let encoded = value.split(separator: "'", maxSplits: 2).last.map(String.init) ?? value
                return encoded.removingPercentEncoding ?? encoded
            }
            if trimmed.lowercased().hasPrefix("filename=") {
                return String(trimmed.dropFirst("filename=".count))
                    .trimmingCharacters(in: CharacterSet(charactersIn: "\" "))
            }
        }
        return nil
    }

    // MARK: - Pause / resume / cancel / retry

    func pause(_ id: UUID) {
        let keys = tasks.keys.filter { $0 == id.uuidString || $0.hasPrefix(id.uuidString + "#") }
        guard !keys.isEmpty else {
            mutate(id) { $0.state = "paused" }
            updateActivity(id, force: true)
            return
        }
        pausingIDs.insert(id)
        // Mark paused up front: the cancellation error can be delivered
        // after the resume-data callbacks finish, and must not flip the
        // item to failed (the reported bug).
        mutate(id) {
            $0.state = "paused"
            $0.failed = false
            $0.isFinished = false
            $0.speedBytesPerSecond = nil
            $0.etaSeconds = nil
        }
        var remaining = keys.count
        for key in keys {
            tasks[key]?.cancel(byProducingResumeData: { [weak self] data in
                Task { @MainActor in
                    guard let self else { return }
                    self.tasks[key] = nil
                    if let segIndex = Self.segmentIndex(fromKey: key) {
                        self.mutate(id) { item in
                            if let i = item.segments?.firstIndex(where: { $0.index == segIndex }) {
                                item.segments?[i].state = "paused"
                                item.segments?[i].resumeData = data
                            }
                        }
                    } else {
                        self.mutate(id) { $0.resumeData = data }
                    }
                    remaining -= 1
                    if remaining == 0 {
                        self.pausingIDs.remove(id)
                        self.mutate(id) {
                            $0.state = "paused"
                            $0.failed = false
                            $0.isFinished = false
                        }
                        self.updateActivity(id, force: true)
                    }
                }
            })
        }
    }

    func resume(_ id: UUID) {
        guard let item = item(for: id) else { return }
        mutate(id) {
            $0.state = "downloading"
            $0.failed = false
            $0.isFinished = false
        }
        if let segments = item.segments, !segments.isEmpty {
            if segments.allSatisfy({ $0.isFinished }) {
                mergeSegments(id: id)
                return
            }
            for segment in segments where !segment.isFinished {
                if tasks["\(id.uuidString)#\(segment.index)"] == nil {
                    launchSegment(itemID: id, segment: segment)
                }
            }
        } else if tasks[id.uuidString] == nil {
            if let data = item.resumeData {
                let task = session.downloadTask(withResumeData: data)
                task.taskDescription = id.uuidString
                tasks[id.uuidString] = task
                taskBaseBytes[id.uuidString] = item.bytesWritten ?? 0
                mutate(id) { $0.resumeData = nil }
                task.resume()
            } else if let url = URL(string: item.sourceURL) {
                var request = URLRequest(url: url)
                for (field, value) in item.requestHeaders ?? [:] {
                    request.setValue(value, forHTTPHeaderField: field)
                }
                beginSingle(itemID: id, request: request)
            }
        }
        startActivity(for: item)
    }

    func cancel(_ id: UUID) {
        cancellingIDs.insert(id)
        for key in tasks.keys.filter({ $0 == id.uuidString || $0.hasPrefix(id.uuidString + "#") }) {
            tasks[key]?.cancel()
            tasks[key] = nil
        }
        mutate(id) {
            $0.state = "cancelled"
            $0.isFinished = true
            $0.speedBytesPerSecond = nil
            $0.etaSeconds = nil
        }
        endActivity(id, finalState: "failed")
    }

    func forget(_ id: UUID) {
        cancellingIDs.insert(id)
        for key in tasks.keys.filter({ $0 == id.uuidString || $0.hasPrefix(id.uuidString + "#") }) {
            tasks[key]?.cancel()
            tasks[key] = nil
        }
        try? FileManager.default.removeItem(at: Self.segmentDirectory(for: id))
        endActivity(id, finalState: "failed", immediate: true)
    }

    func isActive(_ id: UUID) -> Bool {
        tasks.keys.contains { $0 == id.uuidString || $0.hasPrefix(id.uuidString + "#") }
    }

    // MARK: - WKDownload fallback bookkeeping

    func beginExternal(_ item: DownloadItem) { startActivity(for: item) }
    func updateExternal(_ id: UUID, progress: Double) {
        mutate(id, persist: false) { $0.progress = progress }
        updateActivity(id)
    }
    func finishExternal(_ id: UUID, failed: Bool) {
        endActivity(id, finalState: failed ? "failed" : "finished")
    }

    // MARK: - Reconcile after (re)launch

    private func reconcile() {
        session.getAllTasks { [weak self] allTasks in
            Task { @MainActor in
                guard let self, let store = self.store else { return }
                var liveItemIDs: Set<UUID> = []
                for case let task as URLSessionDownloadTask in allTasks {
                    guard let desc = task.taskDescription,
                          let id = Self.itemID(fromKey: desc) else { continue }
                    liveItemIDs.insert(id)
                    self.tasks[desc] = task
                    if let item = store.downloads.first(where: { $0.id == id }) {
                        self.mutate(id) { $0.state = "downloading" }
                        self.startActivity(for: item)
                    }
                }
                for item in store.downloads
                where item.effectiveState == "downloading" && !liveItemIDs.contains(item.id) {
                    self.mutate(item.id) { item in
                        let resumable = item.resumeData != nil
                            || (item.segments?.contains { !$0.isFinished } ?? false)
                        item.state = resumable ? "paused" : "failed"
                        item.failed = !resumable
                        item.isFinished = !resumable
                        item.speedBytesPerSecond = nil
                        item.etaSeconds = nil
                        if var segments = item.segments {
                            for i in segments.indices where segments[i].state == "downloading" {
                                segments[i].state = "paused"
                            }
                            item.segments = segments
                        }
                    }
                }
            }
        }
    }

    nonisolated static func itemID(fromKey key: String) -> UUID? {
        UUID(uuidString: String(key.split(separator: "#").first ?? ""))
    }

    nonisolated static func segmentIndex(fromKey key: String) -> Int? {
        let parts = key.split(separator: "#")
        guard parts.count == 2 else { return nil }
        return Int(parts[1])
    }

    // MARK: - Item mutation

    private func mutate(_ id: UUID, persist: Bool = true,
                        _ change: (inout DownloadItem) -> Void) {
        if let store {
            store.updateDownload(id, persist: persist, change)
            return
        }
        let defaults = UserDefaults.standard
        guard let data = defaults.data(forKey: "downloads"),
              var items = try? JSONDecoder().decode([DownloadItem].self, from: data),
              let index = items.firstIndex(where: { $0.id == id }) else { return }
        change(&items[index])
        if persist, let encoded = try? JSONEncoder().encode(items) {
            defaults.set(encoded, forKey: "downloads")
        }
    }

    private func item(for id: UUID) -> DownloadItem? {
        if let item = store?.downloads.first(where: { $0.id == id }) { return item }
        guard let data = UserDefaults.standard.data(forKey: "downloads"),
              let items = try? JSONDecoder().decode([DownloadItem].self, from: data)
        else { return nil }
        return items.first { $0.id == id }
    }

    // MARK: - Files

    /// Where finished downloads land, per Settings > Downloads >
    /// Location ("downloadLocation" in UserDefaults):
    /// - "private": Documents/Downloads inside the app sandbox.
    /// - "downloads": Documents itself, so files show at the top
    ///   level of Skylark's folder in the Files app — but only if the
    ///   app enables file sharing (UIFileSharingEnabled /
    ///   LSSupportsOpeningDocumentsInPlace in Info.plist); without
    ///   those keys the folder stays app-private either way.
    /// - "icloud": the iCloud ubiquity container's Documents/Downloads,
    ///   visible in Files under iCloud Drive when the app has an
    ///   iCloud container entitlement; falls back to "private" when
    ///   no container is available (no entitlement / iCloud off).
    nonisolated static func downloadsFolder() -> URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let folder: URL
        switch UserDefaults.standard.string(forKey: "downloadLocation") ?? "downloads" {
        case "downloads":
            folder = docs
        case "icloud":
            if let container = FileManager.default
                .url(forUbiquityContainerIdentifier: nil) {
                folder = container
                    .appendingPathComponent("Documents", isDirectory: true)
                    .appendingPathComponent("Downloads", isDirectory: true)
            } else {
                folder = docs.appendingPathComponent("Downloads", isDirectory: true)
            }
        default: // "private"
            folder = docs.appendingPathComponent("Downloads", isDirectory: true)
        }
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    nonisolated static func segmentDirectory(for id: UUID) -> URL {
        downloadsFolder().appendingPathComponent(".segments/\(id.uuidString)", isDirectory: true)
    }

    nonisolated static func segmentFile(for id: UUID, index: Int) -> URL {
        segmentDirectory(for: id).appendingPathComponent("seg-\(index).part")
    }

    nonisolated static func sanitizedFilename(_ name: String) -> String {
        let cleaned = name.replacingOccurrences(of: "/", with: "-")
            .trimmingCharacters(in: .whitespaces)
        return cleaned.isEmpty || cleaned == "." ? "download" : cleaned
    }

    nonisolated static func uniqueDestination(fileName: String) -> URL {
        let folder = downloadsFolder()
        var destination = folder.appendingPathComponent(fileName)
        var counter = 1
        while FileManager.default.fileExists(atPath: destination.path) {
            let base = (fileName as NSString).deletingPathExtension
            let ext = (fileName as NSString).pathExtension
            let name = ext.isEmpty ? "\(base) (\(counter))" : "\(base) (\(counter)).\(ext)"
            destination = folder.appendingPathComponent(name)
            counter += 1
        }
        return destination
    }

    // MARK: - Live Activity

    private func contentState(for item: DownloadItem) -> DownloadActivityAttributes.ContentState {
        DownloadActivityAttributes.ContentState(
            progress: item.progress ?? -1,
            bytesWritten: item.bytesWritten ?? 0,
            totalBytes: item.totalBytes ?? 0,
            speed: item.speedBytesPerSecond ?? 0,
            etaSeconds: item.etaSeconds,
            state: item.effectiveState == "cancelled" ? "failed" : item.effectiveState)
    }

    private func startActivity(for item: DownloadItem) {
        guard activities[item.id] == nil,
              ActivityAuthorizationInfo().areActivitiesEnabled else { return }
        if let existing = Activity<DownloadActivityAttributes>.activities
            .first(where: { $0.attributes.downloadID == item.id.uuidString }) {
            activities[item.id] = existing
            updateActivity(item.id, force: true)
            return
        }
        let attributes = DownloadActivityAttributes(fileName: item.fileName,
                                                    downloadID: item.id.uuidString)
        do {
            activities[item.id] = try Activity.request(
                attributes: attributes,
                content: ActivityContent(state: contentState(for: item), staleDate: nil),
                pushType: nil)
        } catch {
            NSLog("Skylark: Live Activity unavailable: \(error)")
        }
    }

    private func updateActivity(_ id: UUID, force: Bool = false) {
        guard let activity = activities[id], let item = item(for: id) else { return }
        let now = Date()
        if !force, let last = lastActivityUpdate[id], now.timeIntervalSince(last) < 1 { return }
        lastActivityUpdate[id] = now
        let state = contentState(for: item)
        Task { await activity.update(ActivityContent(state: state, staleDate: nil)) }
    }

    private func endActivity(_ id: UUID, finalState: String, immediate: Bool = false) {
        guard let activity = activities.removeValue(forKey: id) else { return }
        var state = item(for: id).map(contentState)
            ?? DownloadActivityAttributes.ContentState(
                progress: finalState == "finished" ? 1 : -1,
                bytesWritten: 0, totalBytes: 0, speed: 0, etaSeconds: nil, state: finalState)
        state.state = finalState
        if finalState == "finished" { state.progress = 1 }
        let content = ActivityContent(state: state, staleDate: nil)
        Task {
            await activity.end(content,
                               dismissalPolicy: immediate
                                   ? .immediate
                                   : .after(Date().addingTimeInterval(4)))
        }
    }
}

// MARK: - URLSessionDownloadDelegate

extension DownloadManager: URLSessionDownloadDelegate {
    nonisolated func urlSession(_ session: URLSession,
                                downloadTask: URLSessionDownloadTask,
                                didWriteData bytesWritten: Int64,
                                totalBytesWritten: Int64,
                                totalBytesExpectedToWrite: Int64) {
        guard let key = downloadTask.taskDescription else { return }
        let suggested = downloadTask.response?.suggestedFilename
        Task { @MainActor in
            self.handleProgress(key: key, written: totalBytesWritten,
                                expected: totalBytesExpectedToWrite,
                                suggestedFilename: suggested)
        }
    }

    nonisolated func urlSession(_ session: URLSession,
                                downloadTask: URLSessionDownloadTask,
                                didFinishDownloadingTo location: URL) {
        guard let key = downloadTask.taskDescription,
              let id = Self.itemID(fromKey: key) else { return }
        // Temp file dies when this returns: move/append synchronously.
        let target: URL
        if let segIndex = Self.segmentIndex(fromKey: key) {
            target = Self.segmentFile(for: id, index: segIndex)
            try? FileManager.default.createDirectory(
                at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            let existingSize = ((try? FileManager.default
                .attributesOfItem(atPath: target.path))?[.size] as? NSNumber)?.int64Value ?? 0
            let tempSize = ((try? FileManager.default
                .attributesOfItem(atPath: location.path))?[.size] as? NSNumber)?.int64Value ?? 0
            // Segment length from persisted item, to decide append vs replace.
            var segmentLength: Int64?
            if let data = UserDefaults.standard.data(forKey: "downloads"),
               let items = try? JSONDecoder().decode([DownloadItem].self, from: data),
               let seg = items.first(where: { $0.id == id })?.segments?
                   .first(where: { $0.index == segIndex }) {
                segmentLength = seg.length
            }
            if existingSize > 0, let segmentLength,
               existingSize + tempSize == segmentLength,
               let handle = try? FileHandle(forWritingTo: target),
               let tempData = try? Data(contentsOf: location) {
                // Resumed remainder: append at offset.
                try? handle.seekToEnd()
                try? handle.write(contentsOf: tempData)
                try? handle.close()
            } else {
                try? FileManager.default.removeItem(at: target)
                try? FileManager.default.moveItem(at: location, to: target)
            }
        } else {
            var destination: URL?
            if let data = UserDefaults.standard.data(forKey: "downloads"),
               let items = try? JSONDecoder().decode([DownloadItem].self, from: data),
               let item = items.first(where: { $0.id == id }) {
                destination = URL(fileURLWithPath: item.filePath)
            }
            target = destination ?? Self.uniqueDestination(
                fileName: Self.sanitizedFilename(
                    downloadTask.response?.suggestedFilename ?? "download"))
            try? FileManager.default.createDirectory(
                at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? FileManager.default.removeItem(at: target)
            try? FileManager.default.moveItem(at: location, to: target)
        }
        let size = ((try? FileManager.default.attributesOfItem(atPath: target.path))?[.size]
            as? NSNumber)?.int64Value
        Task { @MainActor in
            self.handleFinished(key: key, id: id, destination: target, size: size)
        }
    }

    nonisolated func urlSession(_ session: URLSession,
                                task: URLSessionTask,
                                didCompleteWithError error: Error?) {
        guard let key = task.taskDescription,
              let id = Self.itemID(fromKey: key) else { return }
        let resumeData = (error as NSError?)?
            .userInfo[NSURLSessionDownloadTaskResumeData] as? Data
        let message = error?.localizedDescription
        let code = (error as NSError?)?.code
        Task { @MainActor in
            self.handleCompleted(key: key, id: id, errorMessage: message,
                                 resumeData: resumeData, errorCode: code)
        }
    }

    nonisolated func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        Task { @MainActor in
            let handler = self.backgroundCompletionHandler
            self.backgroundCompletionHandler = nil
            handler?()
        }
    }

    // MARK: Delegate handling (main actor)

    private func aggregateAndPublish(id: UUID, now: Date) {
        guard let item = item(for: id) else { return }
        let written: Int64
        if let segments = item.segments, !segments.isEmpty {
            written = segments.reduce(0) { $0 + min($1.bytesWritten, $1.length) }
        } else {
            written = item.bytesWritten ?? 0
        }
        var speed: Double = 0
        if let sample = speedSamples[id] {
            let dt = now.timeIntervalSince(sample.date)
            if dt > 0.2 {
                let instant = Double(max(0, written - sample.bytes)) / dt
                speed = sample.speed > 0 ? sample.speed * 0.6 + instant * 0.4 : instant
                speedSamples[id] = (now, written, speed)
            } else {
                speed = sample.speed
            }
        } else {
            speedSamples[id] = (now, written, 0)
        }
        let total = item.totalBytes
        let shouldPersist = lastPersist[id].map { now.timeIntervalSince($0) >= 2 } ?? true
        if shouldPersist { lastPersist[id] = now }
        mutate(id, persist: shouldPersist) { item in
            item.bytesWritten = written
            if let total, total > 0 {
                item.progress = min(1, Double(written) / Double(total))
                item.etaSeconds = speed > 0
                    ? Double(max(0, total - written)) / speed : nil
            }
            if speed > 0 { item.speedBytesPerSecond = speed }
        }
        updateActivity(id)
    }

    private func handleProgress(key: String, written: Int64, expected: Int64,
                                suggestedFilename: String?) {
        guard let id = Self.itemID(fromKey: key) else { return }
        let base = taskBaseBytes[key] ?? 0
        if let segIndex = Self.segmentIndex(fromKey: key) {
            mutate(id, persist: false) { item in
                guard let i = item.segments?.firstIndex(where: { $0.index == segIndex }),
                      let segment = item.segments?[i] else { return }
                // Resumed tasks may report cumulative or incremental bytes;
                // pick the interpretation that fits the segment length.
                let incremental = base + written
                let effective = written > segment.length - base
                    ? min(segment.length, written)
                    : min(segment.length, incremental)
                item.segments?[i].bytesWritten = max(segment.bytesWritten, effective)
                item.segments?[i].state = "downloading"
            }
        } else {
            mutate(id, persist: false) { item in
                item.state = "downloading"
                item.bytesWritten = max(item.bytesWritten ?? 0, written)
                if expected > 0 { item.totalBytes = expected }
                if let suggestedFilename, !suggestedFilename.isEmpty,
                   suggestedFilename != item.fileName,
                   !FileManager.default.fileExists(atPath: item.filePath) {
                    let dest = Self.uniqueDestination(
                        fileName: Self.sanitizedFilename(suggestedFilename))
                    item.fileName = dest.lastPathComponent
                    item.filePath = dest.path
                }
            }
        }
        aggregateAndPublish(id: id, now: Date())
    }

    private func handleFinished(key: String, id: UUID, destination: URL, size: Int64?) {
        tasks[key] = nil
        taskBaseBytes[key] = nil
        if let segIndex = Self.segmentIndex(fromKey: key) {
            mutate(id) { item in
                if let i = item.segments?.firstIndex(where: { $0.index == segIndex }) {
                    item.segments?[i].state = "finished"
                    let segLength = item.segments?[i].length ?? 0
                    item.segments?[i].bytesWritten = segLength
                    item.segments?[i].resumeData = nil
                }
            }
            aggregateAndPublish(id: id, now: Date())
            if let item = item(for: id),
               let segments = item.segments,
               segments.allSatisfy({ $0.isFinished }) {
                mergeSegments(id: id)
            }
            return
        }
        speedSamples[id] = nil
        let moved = size != nil && FileManager.default.fileExists(atPath: destination.path)
        mutate(id) { item in
            item.fileName = destination.lastPathComponent
            item.filePath = destination.path
            item.state = moved ? "finished" : "failed"
            item.isFinished = true
            item.failed = !moved
            item.progress = moved ? 1 : item.progress
            if let size { item.bytesWritten = size; item.totalBytes = size }
            item.speedBytesPerSecond = nil
            item.etaSeconds = nil
            item.resumeData = nil
        }
        endActivity(id, finalState: moved ? "finished" : "failed")
        if moved { store?.showToast(String(localized: "Download finished")) }
    }

    /// Merge segment files at their offsets and verify total size.
    private func mergeSegments(id: UUID) {
        guard let item = item(for: id), let segments = item.segments,
              let total = item.totalBytes else { return }
        let destination = URL(fileURLWithPath: item.filePath)
        var ok = true
        do {
            try FileManager.default.createDirectory(
                at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? FileManager.default.removeItem(at: destination)
            FileManager.default.createFile(atPath: destination.path, contents: nil)
            let out = try FileHandle(forWritingTo: destination)
            for segment in segments.sorted(by: { $0.index < $1.index }) {
                let file = Self.segmentFile(for: id, index: segment.index)
                let data = try Data(contentsOf: file)
                guard Int64(data.count) == segment.length else { ok = false; break }
                try out.seek(toOffset: UInt64(segment.start))
                try out.write(contentsOf: data)
            }
            try out.close()
        } catch {
            ok = false
        }
        let mergedSize = ((try? FileManager.default
            .attributesOfItem(atPath: destination.path))?[.size] as? NSNumber)?.int64Value
        ok = ok && mergedSize == total
        speedSamples[id] = nil
        if ok {
            try? FileManager.default.removeItem(at: Self.segmentDirectory(for: id))
        }
        mutate(id) { item in
            item.state = ok ? "finished" : "failed"
            item.isFinished = true
            item.failed = !ok
            item.progress = ok ? 1 : item.progress
            item.bytesWritten = ok ? total : item.bytesWritten
            item.speedBytesPerSecond = nil
            item.etaSeconds = nil
            if ok { item.segments = nil }
        }
        endActivity(id, finalState: ok ? "finished" : "failed")
        if ok { store?.showToast(String(localized: "Download finished")) }
    }

    private func handleCompleted(key: String, id: UUID,
                                 errorMessage: String?, resumeData: Data?,
                                 errorCode: Int? = nil) {
        guard let errorMessage else { return }
        let state = item(for: id)?.effectiveState
        if state == "cancelled" || state == "paused" { return }
        // A user pause/cancel surfaces as NSURLErrorCancelled, possibly
        // after pausingIDs was already cleared. With resume data it is a
        // pause, never a failure.
        if errorCode == NSURLErrorCancelled {
            tasks[key] = nil
            taskBaseBytes[key] = nil
            if let segIndex = Self.segmentIndex(fromKey: key) {
                mutate(id) { item in
                    if let i = item.segments?.firstIndex(where: { $0.index == segIndex }) {
                        item.segments?[i].state = "paused"
                        if let resumeData { item.segments?[i].resumeData = resumeData }
                    }
                    item.state = "paused"; item.failed = false; item.isFinished = false
                }
            } else {
                mutate(id) { item in
                    item.state = "paused"; item.failed = false; item.isFinished = false
                    if let resumeData { item.resumeData = resumeData }
                }
            }
            updateActivity(id, force: true)
            return
        }
        if pausingIDs.contains(id) || cancellingIDs.contains(id) {
            if cancellingIDs.contains(id), !isActive(id) {
                cancellingIDs.remove(id)
            }
            return
        }
        tasks[key] = nil
        taskBaseBytes[key] = nil
        if let segIndex = Self.segmentIndex(fromKey: key) {
            mutate(id) { item in
                if let i = item.segments?.firstIndex(where: { $0.index == segIndex }) {
                    item.segments?[i].state = "failed"
                    item.segments?[i].resumeData = resumeData
                }
            }
            // Other segments keep going; only fail the item when none remain.
            if !isActive(id) {
                speedSamples[id] = nil
                mutate(id) {
                    $0.state = "failed"; $0.failed = true; $0.isFinished = true
                    $0.speedBytesPerSecond = nil; $0.etaSeconds = nil
                }
                endActivity(id, finalState: "failed")
                store?.showToast(String(localized: "Download failed") + ": \(errorMessage)")
            } else {
                aggregateAndPublish(id: id, now: Date())
            }
            return
        }
        speedSamples[id] = nil
        mutate(id) { item in
            item.state = "failed"
            item.failed = true
            item.isFinished = true
            item.resumeData = resumeData
            item.speedBytesPerSecond = nil
            item.etaSeconds = nil
        }
        endActivity(id, finalState: "failed")
        store?.showToast(String(localized: "Download failed") + ": \(errorMessage)")
    }
}
