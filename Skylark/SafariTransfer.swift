import Compression
import Foundation

// MARK: - Safari browsing-data transfer
//
// Safari (macOS) exports browsing data as a ZIP containing
// 书签.html / 历史记录.json / 密码.csv / 付款卡.json (Bookmarks.html /
// History.json / Passwords.csv / PaymentCards.json in English).
// Skylark writes exactly the Chinese inner names and imports either
// language's names — or any of the files on its own. An optional
// fifth file, 浏览器设置.json, carries Skylark's own settings for
// Skylark-to-Skylark transfer; it is not part of Safari's format.

enum SafariExportKind: String, CaseIterable, Identifiable {
    case bookmarks, history, cards, passwords, browserSettings
    var id: String { rawValue }

    /// Inner filename inside the export ZIP (Safari's Chinese names).
    var fileName: String {
        switch self {
        case .bookmarks: return "书签.html"
        case .history: return "历史记录.json"
        case .passwords: return "密码.csv"
        case .cards: return "付款卡.json"
        case .browserSettings: return "浏览器设置.json"
        }
    }

    var label: String {
        switch self {
        case .bookmarks: return String(localized: "Bookmarks")
        case .history: return String(localized: "History")
        case .passwords: return String(localized: "Passwords")
        case .cards: return String(localized: "Payment Cards")
        case .browserSettings: return String(localized: "Browser Settings")
        }
    }
}

enum SafariTransferError: LocalizedError {
    case emptySelection
    case unsupportedFile(String)
    case invalidArchive
    case noImportableData
    case entryTooLarge(String)
    case unsupportedCompression(Int)
    case encryptedArchive
    case corruptEntry(String)

    var errorDescription: String? {
        switch self {
        case .emptySelection:
            return String(localized: "Nothing selected to export")
        case .unsupportedFile(let name):
            return String(localized: "Unsupported file") + ": \(name)"
        case .invalidArchive:
            return String(localized: "This ZIP archive could not be read")
        case .noImportableData:
            return String(localized: "No importable data found in this file")
        case .entryTooLarge(let name):
            return String(localized: "File too large to export") + ": \(name)"
        case .unsupportedCompression(let method):
            return String(localized: "Unsupported ZIP compression method") + ": \(method)"
        case .encryptedArchive:
            return String(localized: "Password-protected ZIP archives are not supported")
        case .corruptEntry(let name):
            return String(localized: "Corrupt entry in ZIP archive") + ": \(name)"
        }
    }
}

// MARK: - Minimal ZIP archive (stored + raw DEFLATE)
//
// Apple's Compression framework COMPRESSION_ZLIB is raw DEFLATE
// (RFC 1951, no zlib header/trailer), which is exactly ZIP method 8,
// so no wrapper stripping/reconstruction is needed either way.

enum ZipArchive {
    struct Entry {
        var name: String
        var data: Data
    }

    // MARK: CRC-32 (IEEE, reflected polynomial 0xEDB88320)

    private static let crcTable: [UInt32] = (0...255).map { value in
        var crc = UInt32(value)
        for _ in 0..<8 {
            crc = (crc & 1) != 0 ? 0xEDB8_8320 ^ (crc >> 1) : crc >> 1
        }
        return crc
    }

    static func crc32(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in data {
            crc = crcTable[Int((crc ^ UInt32(byte)) & 0xFF)] ^ (crc >> 8)
        }
        return crc ^ 0xFFFF_FFFF
    }

    // MARK: Deflate / inflate

    static func deflate(_ data: Data) -> Data? {
        guard !data.isEmpty else { return nil }
        let capacity = data.count + data.count / 8 + 1024
        var out = Data(count: capacity)
        let written = out.withUnsafeMutableBytes { destination in
            data.withUnsafeBytes { source in
                compression_encode_buffer(
                    destination.baseAddress!.assumingMemoryBound(to: UInt8.self),
                    capacity,
                    source.baseAddress!.assumingMemoryBound(to: UInt8.self),
                    data.count, nil, COMPRESSION_ZLIB)
            }
        }
        guard written > 0 else { return nil }
        out.count = written
        return out
    }

    static func inflate(_ data: Data, expectedSize: Int) throws -> Data {
        if expectedSize == 0 { return Data() }
        guard !data.isEmpty else { throw SafariTransferError.invalidArchive }
        var out = Data(count: expectedSize)
        let written = out.withUnsafeMutableBytes { destination in
            data.withUnsafeBytes { source in
                compression_decode_buffer(
                    destination.baseAddress!.assumingMemoryBound(to: UInt8.self),
                    expectedSize,
                    source.baseAddress!.assumingMemoryBound(to: UInt8.self),
                    data.count, nil, COMPRESSION_ZLIB)
            }
        }
        guard written == expectedSize else { throw SafariTransferError.invalidArchive }
        return out
    }

    // MARK: Writer

    static func write(entries: [Entry], date: Date = Date()) throws -> Data {
        guard entries.count <= Int(UInt16.max) else {
            throw SafariTransferError.entryTooLarge("archive")
        }
        let (dosTime, dosDate) = dosDateTime(date)
        var archive = Data()
        var central = Data()

        for entry in entries {
            let nameData = Data(entry.name.utf8)
            guard nameData.count <= Int(UInt16.max),
                  entry.data.count <= Int(UInt32.max) else {
                throw SafariTransferError.entryTooLarge(entry.name)
            }
            // Deflate when it actually shrinks the entry, else store.
            var method: UInt16 = 0
            var payload = entry.data
            if let deflated = deflate(entry.data), deflated.count < entry.data.count {
                method = 8
                payload = deflated
            }
            let crc = crc32(entry.data)
            let offset = archive.count
            guard offset <= Int(UInt32.max) else {
                throw SafariTransferError.entryTooLarge(entry.name)
            }
            let versionNeeded: UInt16 = method == 8 ? 20 : 10
            let flags: UInt16 = 0x0800 // UTF-8 filenames

            // Local file header.
            archive.appendLE(UInt32(0x0403_4B50))
            archive.appendLE(versionNeeded)
            archive.appendLE(flags)
            archive.appendLE(method)
            archive.appendLE(dosTime)
            archive.appendLE(dosDate)
            archive.appendLE(crc)
            archive.appendLE(UInt32(payload.count))
            archive.appendLE(UInt32(entry.data.count))
            archive.appendLE(UInt16(nameData.count))
            archive.appendLE(UInt16(0)) // extra length
            archive.append(nameData)
            archive.append(payload)

            // Central directory header (appended after all locals).
            central.appendLE(UInt32(0x0201_4B50))
            central.appendLE(UInt16(20)) // version made by
            central.appendLE(versionNeeded)
            central.appendLE(flags)
            central.appendLE(method)
            central.appendLE(dosTime)
            central.appendLE(dosDate)
            central.appendLE(crc)
            central.appendLE(UInt32(payload.count))
            central.appendLE(UInt32(entry.data.count))
            central.appendLE(UInt16(nameData.count))
            central.appendLE(UInt16(0)) // extra length
            central.appendLE(UInt16(0)) // comment length
            central.appendLE(UInt16(0)) // disk number start
            central.appendLE(UInt16(0)) // internal attributes
            central.appendLE(UInt32(0)) // external attributes
            central.appendLE(UInt32(offset))
            central.append(nameData)
        }

        let centralOffset = archive.count
        archive.append(central)
        // End of central directory.
        archive.appendLE(UInt32(0x0605_4B50))
        archive.appendLE(UInt16(0)) // disk number
        archive.appendLE(UInt16(0)) // central directory start disk
        archive.appendLE(UInt16(entries.count))
        archive.appendLE(UInt16(entries.count))
        archive.appendLE(UInt32(central.count))
        archive.appendLE(UInt32(centralOffset))
        archive.appendLE(UInt16(0)) // comment length
        return archive
    }

    private static func dosDateTime(_ date: Date) -> (time: UInt16, date: UInt16) {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        let parts = calendar.dateComponents(
            [.year, .month, .day, .hour, .minute, .second], from: date)
        let year = min(2107, max(1980, parts.year ?? 1980))
        let dosDate = UInt16((year - 1980) << 9
            | (parts.month ?? 1) << 5
            | (parts.day ?? 1))
        let dosTime = UInt16((parts.hour ?? 0) << 11
            | (parts.minute ?? 0) << 5
            | (parts.second ?? 0) / 2)
        return (dosTime, dosDate)
    }

    // MARK: Reader

    /// Extract every file entry, keyed by its full archive path.
    /// Stored and DEFLATE entries are supported; sizes/CRC come from
    /// the central directory, so data descriptors are handled too.
    static func read(_ data: Data) throws -> [String: Data] {
        let bytes = [UInt8](data)
        func u16(_ offset: Int) throws -> Int {
            guard offset >= 0, offset + 2 <= bytes.count else {
                throw SafariTransferError.invalidArchive
            }
            return Int(bytes[offset]) | Int(bytes[offset + 1]) << 8
        }
        func u32(_ offset: Int) throws -> UInt32 {
            guard offset >= 0, offset + 4 <= bytes.count else {
                throw SafariTransferError.invalidArchive
            }
            return UInt32(bytes[offset])
                | UInt32(bytes[offset + 1]) << 8
                | UInt32(bytes[offset + 2]) << 16
                | UInt32(bytes[offset + 3]) << 24
        }

        // Locate the End Of Central Directory record, tolerating a
        // trailing archive comment.
        guard bytes.count >= 22 else { throw SafariTransferError.invalidArchive }
        var eocd: Int? = nil
        let scanStart = max(0, bytes.count - 22 - 65_535)
        for index in stride(from: bytes.count - 22, through: scanStart, by: -1) {
            if bytes[index] == 0x50, bytes[index + 1] == 0x4B,
               bytes[index + 2] == 0x05, bytes[index + 3] == 0x06,
               index + 22 + (try u16(index + 20)) == bytes.count {
                eocd = index
                break
            }
        }
        guard let eocd else { throw SafariTransferError.invalidArchive }
        let entryCount = try u16(eocd + 10)
        let centralSize = try u32(eocd + 12)
        let centralOffset = try u32(eocd + 16)
        // ZIP64 sentinels: Safari exports never reach these sizes.
        guard entryCount != Int(UInt16.max),
              centralSize != UInt32.max, centralOffset != UInt32.max else {
            throw SafariTransferError.invalidArchive
        }

        var result: [String: Data] = [:]
        var cursor = Int(centralOffset)
        for _ in 0..<entryCount {
            guard try u32(cursor) == 0x0201_4B50 else {
                throw SafariTransferError.invalidArchive
            }
            let flags = try u16(cursor + 8)
            let method = try u16(cursor + 10)
            let crc = try u32(cursor + 16)
            let compressedSize = Int(try u32(cursor + 20))
            let uncompressedSize = Int(try u32(cursor + 24))
            let nameLength = try u16(cursor + 28)
            let extraLength = try u16(cursor + 30)
            let commentLength = try u16(cursor + 32)
            let localOffset = Int(try u32(cursor + 42))
            guard cursor + 46 + nameLength <= bytes.count else {
                throw SafariTransferError.invalidArchive
            }
            let name = String(decoding: bytes[(cursor + 46)..<(cursor + 46 + nameLength)],
                              as: UTF8.self)
            cursor += 46 + nameLength + extraLength + commentLength

            if name.hasSuffix("/") { continue } // directory entry
            if flags & 0x0001 != 0 {
                throw SafariTransferError.encryptedArchive
            }
            guard try u32(localOffset) == 0x0403_4B50 else {
                throw SafariTransferError.corruptEntry(name)
            }
            let localNameLength = try u16(localOffset + 26)
            let localExtraLength = try u16(localOffset + 28)
            let dataStart = localOffset + 30 + localNameLength + localExtraLength
            guard dataStart >= 0, dataStart + compressedSize <= bytes.count else {
                throw SafariTransferError.corruptEntry(name)
            }
            let payload = Data(bytes[dataStart..<(dataStart + compressedSize)])
            let extracted: Data
            switch method {
            case 0:
                extracted = payload
            case 8:
                extracted = try inflate(payload, expectedSize: uncompressedSize)
            default:
                throw SafariTransferError.unsupportedCompression(method)
            }
            guard extracted.count == uncompressedSize, crc32(extracted) == crc else {
                throw SafariTransferError.corruptEntry(name)
            }
            result[name] = extracted
        }
        return result
    }
}

private extension Data {
    mutating func appendLE(_ value: UInt16) {
        append(UInt8(value & 0xFF))
        append(UInt8(value >> 8))
    }

    mutating func appendLE(_ value: UInt32) {
        append(UInt8(value & 0xFF))
        append(UInt8((value >> 8) & 0xFF))
        append(UInt8((value >> 16) & 0xFF))
        append(UInt8((value >> 24) & 0xFF))
    }
}


// MARK: - Browser settings payload （浏览器设置.json)
//
// Skylark-only fifth export file. AI provider configuration is
// included, but API key *values* never are — only key rows (id,
// name, enabled), so re-importing on the same device keeps matching
// Keychain values and a new device gets placeholders to fill in.

struct BrowserSettingsPayload: Codable {
    struct Metadata: Codable {
        var browserName: String
        var browserVersion: String
        var dataType: String
        var exportTimeUsec: Int64
        var schemaVersion: Int

        enum CodingKeys: String, CodingKey {
            case browserName = "browser_name"
            case browserVersion = "browser_version"
            case dataType = "data_type"
            case exportTimeUsec = "export_time_usec"
            case schemaVersion = "schema_version"
        }
    }

    struct ExportedAIKey: Codable {
        var id: UUID
        var name: String
        var enabled: Bool
    }

    struct ExportedAIProvider: Codable {
        var id: UUID
        var name: String
        var baseURL: String
        var model: String
        var enabled: Bool
        var keys: [ExportedAIKey]

        enum CodingKeys: String, CodingKey {
            case id, name, model, enabled, keys
            case baseURL = "base_url"
        }
    }

    struct QuickDialEntry: Codable {
        var title: String
        var url: String
    }

    var metadata: Metadata
    /// Search / general / privacy / content-blocking settings.
    var settings: Settings.Snapshot
    var aiProviders: [ExportedAIProvider]
    var sitePermissionDefaults: [String: String]
    var sitePermissions: [String: [String: String]]
    var userscripts: [Userscript]
    var quickDial: [QuickDialEntry]
    var postalAddresses: [PostalAddress]
    var recentSearches: [String]

    enum CodingKeys: String, CodingKey {
        case metadata, settings, userscripts
        case aiProviders = "ai_providers"
        case sitePermissionDefaults = "site_permission_defaults"
        case sitePermissions = "site_permissions"
        case quickDial = "quick_dial"
        case postalAddresses = "postal_addresses"
        case recentSearches = "recent_searches"
    }

    // Tolerate missing sections so older/partial files still apply.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        metadata = try container.decode(Metadata.self, forKey: .metadata)
        settings = try container.decode(Settings.Snapshot.self, forKey: .settings)
        aiProviders = try container.decodeIfPresent(
            [ExportedAIProvider].self, forKey: .aiProviders) ?? []
        sitePermissionDefaults = try container.decodeIfPresent(
            [String: String].self, forKey: .sitePermissionDefaults) ?? [:]
        sitePermissions = try container.decodeIfPresent(
            [String: [String: String]].self, forKey: .sitePermissions) ?? [:]
        userscripts = try container.decodeIfPresent(
            [Userscript].self, forKey: .userscripts) ?? []
        quickDial = try container.decodeIfPresent(
            [QuickDialEntry].self, forKey: .quickDial) ?? []
        postalAddresses = try container.decodeIfPresent(
            [PostalAddress].self, forKey: .postalAddresses) ?? []
        recentSearches = try container.decodeIfPresent(
            [String].self, forKey: .recentSearches) ?? []
    }

    init(metadata: Metadata, settings: Settings.Snapshot,
         aiProviders: [ExportedAIProvider],
         sitePermissionDefaults: [String: String],
         sitePermissions: [String: [String: String]],
         userscripts: [Userscript], quickDial: [QuickDialEntry],
         postalAddresses: [PostalAddress], recentSearches: [String]) {
        self.metadata = metadata
        self.settings = settings
        self.aiProviders = aiProviders
        self.sitePermissionDefaults = sitePermissionDefaults
        self.sitePermissions = sitePermissions
        self.userscripts = userscripts
        self.quickDial = quickDial
        self.postalAddresses = postalAddresses
        self.recentSearches = recentSearches
    }
}

// MARK: - Export / import

@MainActor
enum SafariTransfer {
    /// "Skylark 浏览器导出_yyyy-MM-dd.zip"; when that name is taken,
    /// appends " 2", " 3", … after the date, before ".zip".
    static func exportFilename(existingNames: Set<String>, date: Date = Date()) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        let base = "Skylark 浏览器导出_\(formatter.string(from: date))"
        var candidate = base + ".zip"
        var suffix = 2
        while existingNames.contains(candidate) {
            candidate = "\(base) \(suffix).zip"
            suffix += 1
        }
        return candidate
    }

    static func makeExport(store: BrowserStore,
                           kinds: Set<SafariExportKind>) throws -> (filename: String, data: Data) {
        try makeExport(store: store, kinds: kinds, existingNames: [], date: Date())
    }

    static func makeExport(store: BrowserStore,
                           kinds: Set<SafariExportKind>,
                           existingNames: Set<String>,
                           date: Date) throws -> (filename: String, data: Data) {
        guard !kinds.isEmpty else { throw SafariTransferError.emptySelection }
        var entries: [ZipArchive.Entry] = []
        // Fixed order, Safari's Chinese inner names. BookmarkHTML.export
        // already places readingList items under a "Reading List" folder.
        if kinds.contains(.bookmarks) {
            entries.append(.init(name: SafariExportKind.bookmarks.fileName,
                                 data: Data(BookmarkHTML.export(store.bookmarks).utf8)))
        }
        if kinds.contains(.history) {
            entries.append(.init(name: SafariExportKind.history.fileName,
                                 data: try historyJSON(store: store, date: date)))
        }
        if kinds.contains(.passwords) {
            entries.append(.init(name: SafariExportKind.passwords.fileName,
                                 data: Data(passwordsCSV(Vault.shared.passwords).utf8)))
        }
        if kinds.contains(.cards) {
            entries.append(.init(name: SafariExportKind.cards.fileName,
                                 data: try cardsJSON(Vault.shared.cards, date: date)))
        }
        if kinds.contains(.browserSettings) {
            entries.append(.init(name: SafariExportKind.browserSettings.fileName,
                                 data: try browserSettingsJSON(store: store, date: date)))
        }
        return (exportFilename(existingNames: existingNames, date: date),
                try ZipArchive.write(entries: entries, date: date))
    }

    /// Import a Safari export ZIP, or a single 书签.html / 历史记录.json /
    /// 密码.csv / 付款卡.json (English names likewise). Passwords and
    /// cards merge into Vault.shared, deduped by URL+username and by
    /// card number digits respectively.
    static func importData(_ data: Data, filename: String,
                           into store: BrowserStore) throws -> ImportSummary {
        let ext = (filename as NSString).pathExtension.lowercased()
        switch ext {
        case "zip":
            return try importArchive(data, into: store)
        case "html", "htm":
            return try importBookmarks(data, into: store, strict: true)
        case "csv":
            return try importPasswords(data)
        case "json":
            return try importJSON(data, filename: filename, into: store)
        default:
            // Unknown/missing extension: sniff the content.
            if data.starts(with: [0x50, 0x4B, 0x03, 0x04]) {
                return try importArchive(data, into: store)
            }
            let text = decodeText(data)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if text.hasPrefix("<") {
                return try importBookmarks(data, into: store, strict: true)
            }
            if text.hasPrefix("{") || text.hasPrefix("[") {
                return try importJSON(data, filename: filename, into: store)
            }
            if text.contains(",") {
                return try importPasswords(data)
            }
            throw SafariTransferError.unsupportedFile(filename)
        }
    }

    // MARK: Export payloads

    private static func metadata(date: Date) -> [String: Any] {
        ["browser_name": "Skylark",
         "browser_version": "1.2",
         "exported_at": ISO8601DateFormatter().string(from: date)]
    }

    private static func jsonData(_ object: Any) throws -> Data {
        try JSONSerialization.data(withJSONObject: object,
                                   options: [.prettyPrinted, .sortedKeys])
    }

    private static func historyJSON(store: BrowserStore, date: Date) throws -> Data {
        // Exact Safari schema: microsecond epochs, data_type, schema_version.
        let history: [[String: Any]] = store.history.map {
            ["url": $0.urlString,
             "time_usec": Int64($0.date.timeIntervalSince1970 * 1_000_000),
             "visit_count": $0.visitCount ?? 1,
             "title": $0.title]
        }
        let meta: [String: Any] = [
            "browser_name": "Skylark",
            "browser_version": "1.2",
            "data_type": "history",
            "export_time_usec": Int64(date.timeIntervalSince1970 * 1_000_000),
            "schema_version": 1,
        ]
        return try jsonData(["metadata": meta, "history": history])
    }

    private static func cardsJSON(_ cards: [PaymentCard], date: Date) throws -> Data {
        // Exact Safari schema keys/types.
        let paymentCards: [[String: Any]] = cards.map {
            ["card_number": $0.number,
             "card_name": $0.cardName ?? "",
             "cardholder_name": $0.name,
             "card_expiration_month": $0.expiryMonth,
             "card_expiration_year": $0.expiryYear,
             "card_last_used_time_usec": Int64(($0.lastUsedAt ?? date).timeIntervalSince1970 * 1_000_000)]
        }
        let meta: [String: Any] = [
            "browser_name": "Skylark",
            "browser_version": "1.2",
            "data_type": "payment_cards",
            "export_time_usec": Int64(date.timeIntervalSince1970 * 1_000_000),
            "schema_version": 1,
        ]
        return try jsonData(["metadata": meta, "payment_cards": paymentCards])
    }

    /// Safari Passwords.csv: Title,URL,Username,Password,Notes,OTPAuth
    /// with RFC 4180 quoting and CRLF line endings.
    static func passwordsCSV(_ passwords: [SavedPassword]) -> String {
        var lines = ["Title,URL,Username,Password,Notes,OTPAuth"]
        for password in passwords {
            lines.append([password.title, password.url, password.username,
                          password.password, password.notes, password.otpAuth]
                .map(csvField).joined(separator: ","))
        }
        return lines.joined(separator: "\r\n") + "\r\n"
    }

    private static func csvField(_ field: String) -> String {
        let needsQuoting = field.contains(",") || field.contains("\"")
            || field.contains("\n") || field.contains("\r")
            || field.first?.isWhitespace == true
            || field.last?.isWhitespace == true
        guard needsQuoting else { return field }
        return "\"" + field.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }

    // MARK: Import dispatch

    private static func importArchive(_ data: Data,
                                      into store: BrowserStore) throws -> ImportSummary {
        let entries = try ZipArchive.read(data)
        var classified: [(kind: SafariExportKind, name: String, data: Data)] = []
        for (name, entryData) in entries {
            if let kind = classify(name: name, data: entryData) {
                classified.append((kind, name, entryData))
            }
        }
        guard !classified.isEmpty else { throw SafariTransferError.noImportableData }
        // Deterministic order: bookmarks, history, passwords, cards.
        let order: [SafariExportKind] = [.bookmarks, .history, .passwords, .cards, .browserSettings]
        classified.sort {
            let lhs = order.firstIndex(of: $0.kind) ?? order.count
            let rhs = order.firstIndex(of: $1.kind) ?? order.count
            return lhs == rhs ? $0.name < $1.name : lhs < rhs
        }
        var summary = ImportSummary()
        for entry in classified {
            switch entry.kind {
            case .bookmarks:
                summary.merge(try importBookmarks(entry.data, into: store, strict: false))
            case .history:
                summary.merge(try importHistory(entry.data, into: store))
            case .passwords:
                summary.merge(try importPasswords(entry.data))
            case .cards:
                summary.merge(try importCards(entry.data))
            case .browserSettings:
                // Applied last so quick-dial flags land on bookmarks
                // imported from the same archive.
                summary.merge(try importBrowserSettings(entry.data, into: store))
            }
        }
        return summary
    }

    /// Match an archive entry to a kind by Chinese or English name,
    /// falling back to extension / JSON content sniffing.
    private static func classify(name: String, data: Data) -> SafariExportKind? {
        let base = (name as NSString).lastPathComponent.lowercased()
        if base.contains("浏览器设置") || base.contains("browser_settings")
            || base.contains("browser settings") || base.contains("browsersettings") {
            return .browserSettings
        }
        if base.contains("书签") || base.contains("bookmark")
            || base.hasSuffix(".html") || base.hasSuffix(".htm") {
            return .bookmarks
        }
        if base.contains("密码") || base.contains("password") || base.hasSuffix(".csv") {
            return .passwords
        }
        if base.contains("付款") || base.contains("银行卡") || base.contains("信用卡")
            || base.contains("payment") || base.contains("card") {
            return .cards
        }
        if base.contains("历史") || base.contains("history") {
            return .history
        }
        if base.hasSuffix(".json") {
            let text = decodeText(data)
            if text.contains("\"browser_settings\"") { return .browserSettings }
            if text.contains("payment_cards") || text.contains("\"cards\"") {
                return .cards
            }
            if text.contains("\"history\"") { return .history }
        }
        return nil
    }

    private static func importJSON(_ data: Data, filename: String,
                                   into store: BrowserStore) throws -> ImportSummary {
        // A Skylark JSON backup dropped here still imports as a backup.
        // Checked first: a backup also contains a "history" key, which
        // content sniffing would otherwise claim. Safari payloads do
        // not decode as SkylarkBackup, so this cannot misroute them.
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if let backup = try? decoder.decode(SkylarkBackup.self, from: data),
           backup.version == 1 {
            return store.importBackup(backup)
        }
        if let kind = classify(name: filename, data: data) {
            switch kind {
            case .history: return try importHistory(data, into: store)
            case .cards: return try importCards(data)
            case .bookmarks: return try importBookmarks(data, into: store, strict: true)
            case .passwords: return try importPasswords(data)
            case .browserSettings: return try importBrowserSettings(data, into: store)
            }
        }
        throw SafariTransferError.noImportableData
    }

    // MARK: Import payloads

    private static func importBookmarks(_ data: Data, into store: BrowserStore,
                                        strict: Bool) throws -> ImportSummary {
        let parsed = BookmarkHTML.parse(decodeText(data))
        if parsed.isEmpty {
            if strict { throw DataTransferError.noBookmarksFound }
            return ImportSummary()
        }
        return store.mergeBookmarks(parsed)
    }

    private static func importHistory(_ data: Data,
                                      into store: BrowserStore) throws -> ImportSummary {
        let items = try jsonItems(data, keys: ["history", "items", "entries"])
        var imported: [HistoryEntry] = []
        for item in items {
            guard let url = stringValue(firstValue(item, ["url", "urlString", "href"])),
                  !url.isEmpty else { continue }
            let title = stringValue(firstValue(item, ["title", "name"])) ?? url
            let date: Date
            if let usec = (item["time_usec"] as? NSNumber)?.doubleValue {
                date = Date(timeIntervalSince1970: usec / 1_000_000)
            } else {
                date = dateValue(firstValue(item, ["last_visited", "lastVisited",
                                                   "visited_at", "visit_time",
                                                   "date", "time"])) ?? Date()
            }
            let visits = (item["visit_count"] as? NSNumber)?.intValue
            imported.append(HistoryEntry(title: title, urlString: url, date: date,
                                         visitCount: visits))
        }
        var summary = ImportSummary()
        var seen = Set(store.history.map { "\($0.urlString)|\($0.date.timeIntervalSince1970)" })
        var fresh: [HistoryEntry] = []
        for entry in imported {
            let key = "\(entry.urlString)|\(entry.date.timeIntervalSince1970)"
            if seen.insert(key).inserted { fresh.append(entry) }
        }
        let freshIDs = Set(fresh.map(\.id))
        let merged = Array((fresh + store.history)
            .sorted { $0.date > $1.date }.prefix(500))
        summary.historyAdded = merged.filter { freshIDs.contains($0.id) }.count
        store.history = merged
        store.persist()
        return summary
    }

    private static func importPasswords(_ data: Data) throws -> ImportSummary {
        let rows = parseCSV(decodeText(data))
            .filter { $0.contains { !$0.trimmingCharacters(in: .whitespaces).isEmpty } }
        guard !rows.isEmpty else { return ImportSummary() }

        // Header row (Safari order Title,URL,Username,Password,Notes,
        // OTPAuth) maps by name, tolerant of casing/spacing/aliases;
        // without a recognizable header, assume Safari column order.
        let aliases: [String: [String]] = [
            "title": ["title", "name"],
            "url": ["url", "website", "site", "webaddress", "address"],
            "username": ["username", "user", "login", "email", "account"],
            "password": ["password", "pass"],
            "notes": ["notes", "note", "comment"],
            "otpAuth": ["otpauth", "otp", "totp", "otpuri", "onetimepassword"],
        ]
        func normalized(_ cell: String) -> String {
            cell.lowercased().filter { $0.isLetter || $0.isNumber }
        }
        var columns: [String: Int] = [:]
        var body = rows
        let header = rows[0].map(normalized)
        if header.contains("password") || header.contains("username") {
            for (field, names) in aliases {
                if let index = header.firstIndex(where: { names.contains($0) }) {
                    columns[field] = index
                }
            }
            body = Array(rows.dropFirst())
        } else {
            columns = ["title": 0, "url": 1, "username": 2,
                       "password": 3, "notes": 4, "otpAuth": 5]
        }
        func value(_ row: [String], _ field: String) -> String {
            guard let index = columns[field], row.indices.contains(index) else { return "" }
            return row[index]
        }

        let vault = Vault.shared
        var seen = Set(vault.passwords.map {
            "\($0.url.trimmingCharacters(in: .whitespaces).lowercased())|\($0.username.lowercased())"
        })
        var summary = ImportSummary()
        for row in body {
            let password = SavedPassword(
                title: value(row, "title"),
                url: value(row, "url").trimmingCharacters(in: .whitespaces),
                username: value(row, "username"),
                password: value(row, "password"),
                notes: value(row, "notes"),
                otpAuth: value(row, "otpAuth"))
            guard !password.password.isEmpty || !password.username.isEmpty else { continue }
            let key = "\(password.url.lowercased())|\(password.username.lowercased())"
            if seen.contains(key) {
                summary.passwordsSkipped += 1
            } else {
                seen.insert(key)
                vault.passwords.append(password)
                summary.passwordsAdded += 1
            }
        }
        if summary.passwordsAdded > 0 { vault.save() }
        return summary
    }

    private static func importCards(_ data: Data) throws -> ImportSummary {
        let items = try jsonItems(data, keys: ["payment_cards", "cards",
                                               "paymentCards", "items"])
        let vault = Vault.shared
        var seen = Set(vault.cards.map(\.digits).filter { !$0.isEmpty })
        var summary = ImportSummary()
        for item in items {
            let number = stringValue(firstValue(item, ["number", "card_number",
                                                       "cardNumber"])) ?? ""
            let digits = number.filter(\.isNumber)
            guard !digits.isEmpty else { continue }
            var month = intValue(firstValue(item, ["card_expiration_month", "expiration_month", "expiry_month",
                                                   "exp_month", "month"])) ?? 0
            var year = intValue(firstValue(item, ["card_expiration_year", "expiration_year", "expiry_year",
                                                  "exp_year", "year"])) ?? 0
            if month == 0 || year == 0,
               let combined = stringValue(firstValue(item, ["expiration", "expiry",
                                                             "expires", "exp_date"])) {
                // "MM/YY" or "MM/YYYY" (also MM-YY).
                let parts = combined.split(whereSeparator: { $0 == "/" || $0 == "-" })
                if parts.count == 2 {
                    month = Int(parts[0].trimmingCharacters(in: .whitespaces)) ?? month
                    year = Int(parts[1].trimmingCharacters(in: .whitespaces)) ?? year
                }
            }
            if year > 0, year < 100 { year += 2000 }
            let card = PaymentCard(
                name: stringValue(firstValue(item, ["name", "cardholder_name",
                                                    "cardholder", "holder"])) ?? "",
                number: number,
                expiryMonth: month,
                expiryYear: year,
                cvc: stringValue(firstValue(item, ["cvc", "cvv", "security_code"])) ?? "",
                cardName: stringValue(firstValue(item, ["card_name", "cardName"])),
                lastUsedAt: (item["card_last_used_time_usec"] as? NSNumber)
                    .map { Date(timeIntervalSince1970: $0.doubleValue / 1_000_000) })
            if seen.contains(digits) {
                summary.cardsSkipped += 1
            } else {
                seen.insert(digits)
                vault.cards.append(card)
                summary.cardsAdded += 1
            }
        }
        if summary.cardsAdded > 0 { vault.save() }
        return summary
    }


    private static func browserSettingsJSON(store: BrowserStore, date: Date) throws -> Data {
        let payload = BrowserSettingsPayload(
            metadata: .init(
                browserName: "Skylark",
                browserVersion: "1.2",
                dataType: "browser_settings",
                exportTimeUsec: Int64(date.timeIntervalSince1970 * 1_000_000),
                schemaVersion: 1),
            settings: store.settings.snapshot,
            aiProviders: AIProviderStore.shared.providers.map { provider in
                .init(id: provider.id, name: provider.name,
                      baseURL: provider.baseURL, model: provider.model,
                      enabled: provider.enabled,
                      keys: provider.keys.map {
                          .init(id: $0.id, name: $0.name, enabled: $0.enabled)
                      })
            },
            sitePermissionDefaults: store.permissionDefaults,
            sitePermissions: store.sitePermissions,
            userscripts: store.userscripts,
            quickDial: store.bookmarks
                .filter { $0.quickDial == true }
                .map { .init(title: $0.title, url: $0.urlString) },
            postalAddresses: Vault.shared.addresses,
            recentSearches: store.recentSearches)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(payload)
    }

    private static func importBrowserSettings(_ data: Data,
                                              into store: BrowserStore) throws -> ImportSummary {
        let payload: BrowserSettingsPayload
        do {
            payload = try JSONDecoder().decode(BrowserSettingsPayload.self, from: data)
        } catch {
            throw SafariTransferError.noImportableData
        }
        var summary = ImportSummary()

        // Settings snapshot (search/general/privacy/content blocking).
        store.settings.apply(payload.settings)
        summary.settingsApplied = true

        // AI providers: upsert by id (else name+base URL). Existing
        // Keychain key values are preserved — imported key rows only
        // carry id/name/enabled, never values.
        let providerStore = AIProviderStore.shared
        for exported in payload.aiProviders {
            let keys = exported.keys.map {
                AIKey(id: $0.id, name: $0.name, enabled: $0.enabled)
            }
            if var existing = providerStore.providers.first(where: {
                $0.id == exported.id
                    || ($0.name == exported.name && $0.baseURL == exported.baseURL)
            }) {
                existing.name = exported.name
                existing.baseURL = exported.baseURL
                existing.model = exported.model
                existing.enabled = exported.enabled
                // Merge key rows; keep existing rows the file lacks
                // so their Keychain values are not orphaned.
                var merged = keys
                for old in existing.keys where !merged.contains(where: { $0.id == old.id }) {
                    merged.append(old)
                }
                existing.keys = merged
                providerStore.update(existing)
            } else {
                providerStore.update(AIProvider(
                    id: exported.id, name: exported.name,
                    baseURL: exported.baseURL, model: exported.model,
                    enabled: exported.enabled, keys: keys))
            }
        }

        // Site permission defaults + per-site exceptions.
        store.applyImportedSitePermissions(
            defaults: payload.sitePermissionDefaults,
            exceptions: payload.sitePermissions)

        // Userscripts merge, deduped like the JSON backup.
        let scriptKeys = Set(store.userscripts.map { "\($0.name)|\($0.match)|\($0.code)" })
        for script in payload.userscripts
        where !scriptKeys.contains("\(script.name)|\(script.match)|\(script.code)") {
            store.userscripts.append(script)
            summary.userscriptsAdded += 1
        }

        // Quick-dial flags land on matching bookmarks; a missing
        // bookmark is created so the flag is not lost.
        for entry in payload.quickDial {
            if let index = store.bookmarks.firstIndex(where: { $0.urlString == entry.url }) {
                store.bookmarks[index].quickDial = true
            } else {
                store.bookmarks.append(Bookmark(
                    title: entry.title, urlString: entry.url,
                    dateAdded: Date(), quickDial: true))
            }
        }

        // Postal addresses merge by id / full-content equality.
        let vault = Vault.shared
        for address in payload.postalAddresses
        where !vault.addresses.contains(where: {
            $0.id == address.id
                || ($0.name == address.name && $0.street == address.street
                    && $0.city == address.city && $0.zip == address.zip)
        }) {
            vault.addresses.append(address)
        }
        vault.save()

        if !payload.recentSearches.isEmpty {
            var merged = payload.recentSearches
            for term in store.recentSearches where !merged.contains(term) {
                merged.append(term)
            }
            store.recentSearches = Array(merged.prefix(20))
            UserDefaults.standard.set(store.recentSearches, forKey: "recentSearches")
        }

        store.persist()
        store.refreshAllWebViews()
        return summary
    }

    // MARK: Parsing helpers

    private static func decodeText(_ data: Data) -> String {
        if let text = String(data: data, encoding: .utf8) { return text }
        if let text = String(data: data, encoding: .utf16) { return text }
        return String(decoding: data, as: UTF8.self)
    }

    /// Top-level JSON array, or the first array under one of `keys`.
    private static func jsonItems(_ data: Data, keys: [String]) throws -> [[String: Any]] {
        let object: Any
        do {
            object = try JSONSerialization.jsonObject(with: data)
        } catch {
            throw SafariTransferError.noImportableData
        }
        if let array = object as? [[String: Any]] { return array }
        if let dictionary = object as? [String: Any] {
            for key in keys {
                if let array = dictionary[key] as? [[String: Any]] { return array }
            }
        }
        throw SafariTransferError.noImportableData
    }

    private static func firstValue(_ item: [String: Any], _ keys: [String]) -> Any? {
        for key in keys {
            if let value = item[key] { return value }
        }
        return nil
    }

    private static func stringValue(_ value: Any?) -> String? {
        switch value {
        case let string as String: return string
        case let number as NSNumber: return number.stringValue
        default: return nil
        }
    }

    private static func intValue(_ value: Any?) -> Int? {
        switch value {
        case let number as NSNumber: return number.intValue
        case let string as String:
            return Int(string.trimmingCharacters(in: .whitespaces))
        default: return nil
        }
    }

    /// ISO 8601 string, or epoch seconds / milliseconds.
    private static func dateValue(_ value: Any?) -> Date? {
        switch value {
        case let number as NSNumber:
            let raw = number.doubleValue
            guard raw > 0 else { return nil }
            return Date(timeIntervalSince1970: raw > 1e12 ? raw / 1000 : raw)
        case let string as String:
            let trimmed = string.trimmingCharacters(in: .whitespaces)
            let iso = ISO8601DateFormatter()
            if let date = iso.date(from: trimmed) { return date }
            iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let date = iso.date(from: trimmed) { return date }
            if let epoch = Double(trimmed), epoch > 0 {
                return Date(timeIntervalSince1970: epoch > 1e12 ? epoch / 1000 : epoch)
            }
            let fallback = DateFormatter()
            fallback.locale = Locale(identifier: "en_US_POSIX")
            fallback.dateFormat = "yyyy-MM-dd HH:mm:ss"
            return fallback.date(from: trimmed)
        default:
            return nil
        }
    }

    /// Tolerant RFC 4180 parser: quoted fields, "" escapes, embedded
    /// commas/newlines, CRLF or LF endings, optional BOM.
    static func parseCSV(_ text: String) -> [[String]] {
        var input = text
        if input.hasPrefix("\u{FEFF}") { input.removeFirst() }
        var rows: [[String]] = []
        var row: [String] = []
        var field = ""
        var inQuotes = false
        var fieldStarted = false
        let characters = Array(input)
        var index = 0
        while index < characters.count {
            let character = characters[index]
            if inQuotes {
                if character == "\"" {
                    if index + 1 < characters.count, characters[index + 1] == "\"" {
                        field.append("\"")
                        index += 1
                    } else {
                        inQuotes = false
                    }
                } else {
                    field.append(character)
                }
            } else if character == "\"", !fieldStarted {
                inQuotes = true
                fieldStarted = true
            } else if character == "," {
                row.append(field)
                field = ""
                fieldStarted = false
            } else if character == "\r" || character == "\n" {
                if character == "\r", index + 1 < characters.count,
                   characters[index + 1] == "\n" {
                    index += 1
                }
                row.append(field)
                rows.append(row)
                row = []
                field = ""
                fieldStarted = false
            } else {
                field.append(character)
                fieldStarted = true
            }
            index += 1
        }
        if fieldStarted || !field.isEmpty || !row.isEmpty {
            row.append(field)
            rows.append(row)
        }
        return rows
    }
}
