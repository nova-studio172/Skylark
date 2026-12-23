import Foundation
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Safari-compatible bookmark HTML (Netscape Bookmark format)
//
// Export follows Safari's exact Netscape layout, including its
// `BookmarksBar` Favorites folder. Import remains tolerant of the
// attribute variations used by Safari, Chrome and Firefox.

enum BookmarkHTML {
    // MARK: Export

    /// Exact Safari layout: no generated-file comment and no outer
    /// `<DL>`. Quick-dial bookmarks are Safari Favorites, written in
    /// the `BookmarksBar` folder; everything else follows outside it.
    static func export(_ bookmarks: [Bookmark]) -> String {
        var favorites: [Bookmark] = []
        var others: [Bookmark] = []

        for bookmark in bookmarks {
            var copy = bookmark
            let folder = normalizedFolder(bookmark.folder)
            // Bookmarks imported by older Skylark versions may carry
            // Safari's Favorites folder as an ordinary folder path.
            if folder == "个人收藏" || folder == "BookmarksBar" {
                copy.folder = nil
                copy.quickDial = true
            } else if folder.hasPrefix("个人收藏/") {
                copy.folder = String(folder.dropFirst("个人收藏/".count))
                copy.quickDial = true
            } else if folder.hasPrefix("BookmarksBar/") {
                copy.folder = String(folder.dropFirst("BookmarksBar/".count))
                copy.quickDial = true
            } else {
                copy.folder = folder.isEmpty ? nil : folder
            }

            // Reading List items use Safari's special folder. A
            // quick-dial item stays in Favorites; its folder (if any)
            // is preserved below that folder.
            if copy.readingList == true, copy.quickDial != true {
                if let existing = copy.folder, !existing.isEmpty,
                   existing != "阅读列表", existing != "Reading List",
                   !existing.hasPrefix("阅读列表/"),
                   !existing.hasPrefix("Reading List/") {
                    copy.folder = "阅读列表/" + existing
                } else if (copy.folder ?? "").isEmpty {
                    copy.folder = "阅读列表"
                }
            }

            if copy.quickDial == true {
                favorites.append(copy)
            } else {
                others.append(copy)
            }
        }

        var out = """
        <!DOCTYPE NETSCAPE-Bookmark-file-1>
        <HTML>
        <META HTTP-EQUIV="Content-Type" CONTENT="text/html; charset=UTF-8">
        <TITLE>书签</TITLE>
        <H1>书签</H1>
        <DT><H3 id="BookmarksBar">个人收藏</H3>
        <DL><p>

        """
        out += render(bookmarks: favorites, indent: 1)
        out += "</DL><p>\n"
        out += render(bookmarks: others, indent: 0)
        out += "</HTML>\n"
        return out
    }

    /// Render root bookmarks first, then folders in first-appearance
    /// order, nested by their "/" path.
    private static func render(bookmarks: [Bookmark], indent: Int) -> String {
        var out = ""
        for bookmark in bookmarks where normalizedFolder(bookmark.folder).isEmpty {
            out += bookmarkLine(bookmark, indent: indent)
        }
        let tree = FolderNode.build(
            from: bookmarks.filter { !normalizedFolder($0.folder).isEmpty })
        out += tree.render(indent: indent)
        return out
    }

    private static func normalizedFolder(_ folder: String?) -> String {
        (folder ?? "")
            .split(separator: "/")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: "/")
    }

    private static func bookmarkLine(_ bookmark: Bookmark, indent: Int) -> String {
        let pad = String(repeating: "\t", count: indent)
        let title = bookmark.title.isEmpty ? bookmark.urlString : bookmark.title
        return "\(pad)<DT><A HREF=\"\(escape(bookmark.urlString))\">\(escape(title))</A>\n"
    }

    private final class FolderNode {
        var childNames: [String] = []
        var children: [String: FolderNode] = [:]
        var bookmarks: [Bookmark] = []

        static func build(from bookmarks: [Bookmark]) -> FolderNode {
            let root = FolderNode()
            for bookmark in bookmarks {
                var node = root
                for component in normalizedFolder(bookmark.folder)
                    .split(separator: "/").map(String.init) {
                    if node.children[component] == nil {
                        node.children[component] = FolderNode()
                        node.childNames.append(component)
                    }
                    node = node.children[component]!
                }
                node.bookmarks.append(bookmark)
            }
            return root
        }

        func render(indent: Int) -> String {
            var out = ""
            let pad = String(repeating: "\t", count: indent)
            for name in childNames {
                guard let node = children[name] else { continue }
                if indent == 0, name == "阅读列表" || name == "Reading List" {
                    out += "\(pad)<DT><H3 id=\"com.apple.ReadingList\">阅读列表</H3>\n"
                } else {
                    out += "\(pad)<DT><H3>\(escape(name))</H3>\n"
                }
                out += "\(pad)<DL><p>\n"
                for bookmark in node.bookmarks {
                    out += bookmarkLine(bookmark, indent: indent + 1)
                }
                out += node.render(indent: indent + 1)
                out += "\(pad)</DL><p>\n"
            }
            return out
        }
    }

    private static func escape(_ string: String) -> String {
        string
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }

    // MARK: Import (tolerant parser)

    private struct FolderContext {
        var name: String
        var isFavorites: Bool
        var isReadingList: Bool
    }

    /// Parses Netscape bookmark HTML from Safari/Chrome/Firefox.
    /// Safari's `BookmarksBar` folder maps to quick dial (Favorites),
    /// excluding that component from the stored folder path. Tolerates
    /// attribute order/casing, missing ADD_DATE, ICON data URIs
    /// (skipped), and unclosed DT/DD tags. Non-web schemes are skipped.
    static func parse(_ html: String) -> [Bookmark] {
        var bookmarks: [Bookmark] = []
        // One entry per open DL; nil is an anonymous DL (for example
        // Chrome's outer list), keeping nesting depth balanced.
        var folderStack: [FolderContext?] = []
        var pendingFolder: FolderContext?

        // Tokenize the tags we care about, in document order.
        let pattern = #"(?is)<(/?)(DL|H3|A)\b([^>]*)>(?:([^<]*)</\2>)?"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        let ns = html as NSString
        regex.enumerateMatches(in: html, range: NSRange(location: 0, length: ns.length)) { match, _, _ in
            guard let match else { return }
            let closing = ns.substring(with: match.range(at: 1)) == "/"
            let tag = ns.substring(with: match.range(at: 2)).uppercased()
            let attrs = match.range(at: 3).location == NSNotFound
                ? "" : ns.substring(with: match.range(at: 3))
            let text = match.range(at: 4).location == NSNotFound
                ? "" : decodeEntities(ns.substring(with: match.range(at: 4)))
                    .trimmingCharacters(in: .whitespacesAndNewlines)

            switch (tag, closing) {
            case ("DL", false):
                folderStack.append(pendingFolder)
                pendingFolder = nil
            case ("DL", true):
                if !folderStack.isEmpty { folderStack.removeLast() }
                pendingFolder = nil
            case ("H3", false):
                let id = attribute("id", in: attrs)
                pendingFolder = FolderContext(
                    name: text,
                    isFavorites: id == "BookmarksBar"
                        || attribute("PERSONAL_TOOLBAR_FOLDER", in: attrs) != nil,
                    isReadingList: id == "com.apple.ReadingList")
            case ("A", false):
                guard let href = attribute("HREF", in: attrs) else { return }
                let url = decodeEntities(href)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                guard let parsed = URL(string: url),
                      let scheme = parsed.scheme?.lowercased(),
                      ["http", "https", "ftp"].contains(scheme) else { return }

                let contexts = folderStack.compactMap { $0 }
                let quickDial = contexts.contains { $0.isFavorites }
                var readingList = contexts.contains { $0.isReadingList }
                var components = contexts
                    .filter { !$0.isFavorites && !$0.isReadingList }
                    .map(\.name)
                    .filter { !$0.isEmpty }
                // Older Safari/other-browser exports may use only a
                // named Reading List folder without Safari's id.
                if let first = components.first,
                   first == "阅读列表" || first == "Reading List" {
                    readingList = true
                    components.removeFirst()
                }
                let folder = components.joined(separator: "/")
                let date = attribute("ADD_DATE", in: attrs)
                    .flatMap { TimeInterval($0) }
                    .map { Date(timeIntervalSince1970: $0) }
                bookmarks.append(Bookmark(
                    title: text.isEmpty ? url : text,
                    urlString: url,
                    folder: folder.isEmpty ? nil : folder,
                    dateAdded: date,
                    quickDial: quickDial ? true : nil,
                    readingList: readingList ? true : nil))
            default:
                break
            }
        }
        return bookmarks
    }

    private static func attribute(_ name: String, in attrs: String) -> String? {
        let pattern = "(?i)\\b\(name)\\s*=\\s*(?:\"([^\"]*)\"|'([^']*)'|([^\\s>]+))"
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(
                in: attrs, range: NSRange(location: 0, length: (attrs as NSString).length))
        else { return nil }
        let ns = attrs as NSString
        for group in 1...3 where match.range(at: group).location != NSNotFound {
            return ns.substring(with: match.range(at: group))
        }
        return nil
    }

    static func decodeEntities(_ string: String) -> String {
        var result = string
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&apos;", with: "'")
            .replacingOccurrences(of: "&nbsp;", with: " ")
        // Numeric entities &#123; / &#x1F600;
        if let regex = try? NSRegularExpression(pattern: "&#(x?[0-9a-fA-F]+);") {
            let ns = result as NSString
            var rebuilt = ""
            var last = 0
            regex.enumerateMatches(in: result, range: NSRange(location: 0, length: ns.length)) { match, _, _ in
                guard let match else { return }
                rebuilt += ns.substring(with: NSRange(location: last,
                                                      length: match.range.location - last))
                let code = ns.substring(with: match.range(at: 1))
                let value = code.hasPrefix("x") || code.hasPrefix("X")
                    ? UInt32(code.dropFirst(), radix: 16)
                    : UInt32(code)
                if let value, let scalar = Unicode.Scalar(value) {
                    rebuilt += String(Character(scalar))
                }
                last = match.range.location + match.range.length
            }
            rebuilt += ns.substring(from: last)
            result = rebuilt
        }
        return result.replacingOccurrences(of: "&amp;", with: "&")
    }
}

// MARK: - Full backup (versioned JSON, API key excluded)

struct SkylarkBackup: Codable {
    var version: Int = 1
    var exportedAt: Date = Date()
    var bookmarks: [Bookmark]
    var history: [HistoryEntry]
    var userscripts: [Userscript]
    var settings: Settings.Snapshot
}

struct ImportSummary {
    var bookmarksAdded = 0
    var bookmarksSkipped = 0
    var historyAdded = 0
    var userscriptsAdded = 0
    var passwordsAdded = 0
    var passwordsSkipped = 0
    var cardsAdded = 0
    var cardsSkipped = 0
    var settingsApplied = false

    /// Fold another import step's counts into this summary (used by
    /// SafariTransfer when one archive carries several kinds).
    mutating func merge(_ other: ImportSummary) {
        bookmarksAdded += other.bookmarksAdded
        bookmarksSkipped += other.bookmarksSkipped
        historyAdded += other.historyAdded
        userscriptsAdded += other.userscriptsAdded
        passwordsAdded += other.passwordsAdded
        passwordsSkipped += other.passwordsSkipped
        cardsAdded += other.cardsAdded
        cardsSkipped += other.cardsSkipped
        settingsApplied = settingsApplied || other.settingsApplied
    }

    var message: String {
        var parts: [String] = []
        if bookmarksAdded > 0 || bookmarksSkipped > 0 {
            parts.append(String(localized: "Bookmarks") + ": +\(bookmarksAdded)"
                + (bookmarksSkipped > 0
                   ? " (" + String(localized: "skipped duplicates") + " \(bookmarksSkipped))"
                   : ""))
        }
        if historyAdded > 0 {
            parts.append(String(localized: "History") + ": +\(historyAdded)")
        }
        if passwordsAdded > 0 || passwordsSkipped > 0 {
            parts.append(String(localized: "Passwords") + ": +\(passwordsAdded)"
                + (passwordsSkipped > 0
                   ? " (" + String(localized: "skipped duplicates") + " \(passwordsSkipped))"
                   : ""))
        }
        if cardsAdded > 0 || cardsSkipped > 0 {
            parts.append(String(localized: "Payment Cards") + ": +\(cardsAdded)"
                + (cardsSkipped > 0
                   ? " (" + String(localized: "skipped duplicates") + " \(cardsSkipped))"
                   : ""))
        }
        if userscriptsAdded > 0 {
            parts.append(String(localized: "Userscripts") + ": +\(userscriptsAdded)")
        }
        if settingsApplied {
            parts.append(String(localized: "Settings applied"))
        }
        return parts.isEmpty ? String(localized: "Nothing new to import")
                             : parts.joined(separator: " · ")
    }
}

@MainActor
extension BrowserStore {
    /// Merge imported bookmarks, deduping by URL (existing wins, so a
    /// re-import is a no-op). Imported order is preserved after the
    /// existing bookmarks.
    @discardableResult
    func mergeBookmarks(_ imported: [Bookmark]) -> ImportSummary {
        var summary = ImportSummary()
        var seen = Set(bookmarks.map { $0.urlString })
        for bookmark in imported {
            if seen.contains(bookmark.urlString) {
                summary.bookmarksSkipped += 1
                // A duplicate that arrives as a Favorite or Reading
                // List item still upgrades the existing flags.
                if let index = bookmarks.firstIndex(
                    where: { $0.urlString == bookmark.urlString }) {
                    if bookmark.quickDial == true {
                        bookmarks[index].quickDial = true
                    }
                    if bookmark.readingList == true {
                        bookmarks[index].readingList = true
                    }
                }
            } else {
                seen.insert(bookmark.urlString)
                bookmarks.append(bookmark)
                summary.bookmarksAdded += 1
            }
        }
        persist()
        return summary
    }

    func makeBackup() -> SkylarkBackup {
        SkylarkBackup(bookmarks: bookmarks,
                      history: history,
                      userscripts: userscripts,
                      settings: settings.snapshot)
    }

    @discardableResult
    func importBackup(_ backup: SkylarkBackup) -> ImportSummary {
        var summary = mergeBookmarks(backup.bookmarks)

        let historyKeys = Set(history.map { "\($0.urlString)|\($0.date.timeIntervalSince1970)" })
        let newHistory = backup.history.filter {
            !historyKeys.contains("\($0.urlString)|\($0.date.timeIntervalSince1970)")
        }
        history = Array((newHistory + history)
            .sorted { $0.date > $1.date }.prefix(500))
        summary.historyAdded = newHistory.count

        let scriptKeys = Set(userscripts.map { "\($0.name)|\($0.match)|\($0.code)" })
        for script in backup.userscripts
        where !scriptKeys.contains("\(script.name)|\(script.match)|\(script.code)") {
            userscripts.append(script)
            summary.userscriptsAdded += 1
        }

        settings.apply(backup.settings)
        summary.settingsApplied = true
        persist()
        refreshAllWebViews()
        return summary
    }
}

// MARK: - File documents for fileExporter

struct TextFileDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.html, .json, .plainText] }
    var text: String

    init(text: String) { self.text = text }

    init(configuration: ReadConfiguration) throws {
        let data = configuration.file.regularFileContents ?? Data()
        text = String(decoding: data, as: UTF8.self)
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: Data(text.utf8))
    }
}

enum DataTransferError: LocalizedError {
    case unreadableFile
    case noBookmarksFound
    case unsupportedBackupVersion(Int)

    var errorDescription: String? {
        switch self {
        case .unreadableFile:
            return String(localized: "Could not read the selected file")
        case .noBookmarksFound:
            return String(localized: "No bookmarks found in this file")
        case .unsupportedBackupVersion(let version):
            return String(localized: "Unsupported backup version") + ": \(version)"
        }
    }
}

@MainActor
enum DataTransfer {
    static func readText(from url: URL) throws -> String {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard let data = try? Data(contentsOf: url) else {
            throw DataTransferError.unreadableFile
        }
        if let text = String(data: data, encoding: .utf8) { return text }
        // Safari exports UTF-8, but tolerate UTF-16 / Latin-1 files.
        if let text = String(data: data, encoding: .utf16) { return text }
        return String(decoding: data, as: UTF8.self)
    }

    static func importBookmarks(from url: URL, into store: BrowserStore) throws -> ImportSummary {
        let parsed = BookmarkHTML.parse(try readText(from: url))
        guard !parsed.isEmpty else { throw DataTransferError.noBookmarksFound }
        return store.mergeBookmarks(parsed)
    }

    static func backupJSON(from store: BrowserStore) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(store.makeBackup())
        return String(decoding: data, as: UTF8.self)
    }

    static func importBackup(from url: URL, into store: BrowserStore) throws -> ImportSummary {
        let text = try readText(from: url)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let backup: SkylarkBackup
        do {
            backup = try decoder.decode(SkylarkBackup.self, from: Data(text.utf8))
        } catch {
            throw DataTransferError.unreadableFile
        }
        guard backup.version == 1 else {
            throw DataTransferError.unsupportedBackupVersion(backup.version)
        }
        return store.importBackup(backup)
    }
}
