// SPDX-License-Identifier: GPL-3.0-or-later
// Fork-only Hydra store: models, persistence paths and small helpers.
//
// Kept apart from upstream's stores: sources, catalogue cache, TorBox token and
// imports live in their own files, and the only shared entry point is the Hydra
// tab in the tab bar. No upstream Settings, Stores or Library model code is
// changed. Log tag: [hydra] (counts and short reason codes, never source URLs
// or tokens).

import Foundation
import Security

enum HydraLog {
    static func event(_ message: String) {
        LogStore.shared.log("[hydra] " + message)
    }
}

enum HydraError: LocalizedError {
    case message(String)
    case http(Int)
    case badSource(String)
    case noDownloadLink
    case notCached
    case archiveUnsupported(String)
    case archiveDamaged(String)
    case unsafePath(String)
    case diskSpace(needed: Int64)
    case cancelled

    var errorDescription: String? {
        switch self {
        case .message(let text): return text
        case .http(let code): return "The server answered with HTTP \(code)."
        case .badSource(let what): return "This Hydra source could not be used: \(what)."
        case .noDownloadLink:
            return "This version has no link Madeira can download. Add another Hydra source or a direct link."
        case .notCached:
            return "This torrent is not cached on TorBox, and this version has no direct download link."
        case .archiveUnsupported(let what):
            return "This archive could not be unpacked (\(what))."
        case .archiveDamaged(let what):
            return "The downloaded archive is damaged (\(what))."
        case .unsafePath(let name):
            return "The archive has a file Madeira will not unpack (\(name))."
        case .diskSpace(let needed):
            return "Not enough free space: this download needs about \(ByteCountFormatter.string(fromByteCount: needed, countStyle: .file)) more. Free some space, then try again."
        case .cancelled:
            return "Cancelled."
        }
    }
}

/// Hydra-only settings. UserDefaults, not madeira.cfg: no upstream config catalog
/// entry is needed and upstream's generated catalog stays untouched.
enum HydraSettings {
    static let workersKey = "madeira.hydra.downloadWorkers"
    static let defaultWorkers = 8
    static let torBoxWorkersKey = "madeira.hydra.torboxWorkers"
    static let defaultTorBoxWorkers = 12
    static let workerRange = 1...32

    static var workerCount: Int {
        get {
            let stored = UserDefaults.standard.integer(forKey: workersKey)
            let value = stored == 0 ? defaultWorkers : stored
            return min(workerRange.upperBound, max(workerRange.lowerBound, value))
        }
        set {
            UserDefaults.standard.set(min(workerRange.upperBound, max(workerRange.lowerBound, newValue)), forKey: workersKey)
        }
    }

    /// Parallel Range connections used for TorBox requestdl files. 12 matches
    /// Hydra Launcher's TorBox connection cap; 1 uses one stream per file.
    static var torBoxWorkerCount: Int {
        get {
            let stored = UserDefaults.standard.integer(forKey: torBoxWorkersKey)
            let value = stored == 0 ? defaultTorBoxWorkers : stored
            return min(workerRange.upperBound, max(workerRange.lowerBound, value))
        }
        set {
            UserDefaults.standard.set(min(workerRange.upperBound, max(workerRange.lowerBound, newValue)), forKey: torBoxWorkersKey)
        }
    }
}

/// TorBox API token: this device's Keychain only, readable from the first unlock
/// so a running download keeps working with the screen locked.
enum HydraTorBoxKeyStore {
    private static let service = "madeira.hydra.torbox"
    private static let account = "token"

    static func load() -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess, let data = item as? Data,
              let token = String(data: data, encoding: .utf8), !token.isEmpty else { return nil }
        return token
    }

    @discardableResult
    static func save(_ token: String) -> Bool {
        delete()
        let item: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecValueData as String: Data(token.utf8),
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
            kSecAttrSynchronizable as String: false,
        ]
        return SecItemAdd(item as CFDictionary, nil) == errSecSuccess
    }

    static func delete() {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
    }
}

/// Files Hydra owns: small JSON files in Application Support, temp downloads
/// excluded from backup, and extracted games under drive_c/Hydra.
enum HydraStoreFiles {
    private static let fm = FileManager.default

    static let root: URL = {
        let base = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("Madeira", isDirectory: true).appendingPathComponent("hydra", isDirectory: true)
    }()

    static var sourcesURL: URL { root.appendingPathComponent("sources.json") }
    static var importsURL: URL { root.appendingPathComponent("imports.json") }
    static var metadataURL: URL { root.appendingPathComponent("metadata.json") }
    static var feedsFolder: URL { root.appendingPathComponent("feeds", isDirectory: true) }
    static var downloadsFolder: URL { root.appendingPathComponent("downloads", isDirectory: true) }

    static var drive: URL { LibraryModel.drive }
    static var gamesRoot: URL { drive.appendingPathComponent("Hydra", isDirectory: true) }
    static var stagingRoot: URL { drive.appendingPathComponent(".hydra-import", isDirectory: true) }

    static func feedURL(_ id: UUID) -> URL {
        feedsFolder.appendingPathComponent(id.uuidString + ".json")
    }

    static func jobTemp(_ id: UUID) -> URL {
        downloadsFolder.appendingPathComponent(id.uuidString, isDirectory: true)
    }

    static func jobStaging(_ id: UUID) -> URL {
        stagingRoot.appendingPathComponent(id.uuidString, isDirectory: true)
    }

    static func prepare() {
        try? fm.createDirectory(at: root, withIntermediateDirectories: true)
        try? fm.createDirectory(at: feedsFolder, withIntermediateDirectories: true)
        try? fm.createDirectory(at: downloadsFolder, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var temp = downloadsFolder
        try? temp.setResourceValues(values)
        try? fm.createDirectory(at: gamesRoot, withIntermediateDirectories: true)
    }

    /// Removes half-finished downloads and extraction folders from an earlier
    /// run. Pending imports (already renamed into drive_c/Hydra) are not touched.
    static func sweepTemporary() {
        for folder in [downloadsFolder, stagingRoot] {
            let names = (try? fm.contentsOfDirectory(atPath: folder.path)) ?? []
            for name in names { try? fm.removeItem(at: folder.appendingPathComponent(name)) }
        }
    }

    static func read<T: Decodable>(_ type: T.Type, from url: URL) -> T? {
        guard let data = try? Data(contentsOf: url), data.count <= 32 << 20 else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }

    static func write<T: Encodable>(_ value: T, to url: URL) {
        guard let data = try? JSONEncoder().encode(value) else { return }
        try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }
}

struct HydraSource: Codable, Identifiable, Hashable, Sendable {
    var id = UUID()
    var name: String
    var urlString: String
    var enabled = true
    var etag: String?
    var lastFetched: Date?
    var lastError: String?

    var url: URL? { URL(string: urlString) }
}

struct HydraFeedDownload: Codable, Hashable, Sendable, Identifiable {
    var sourceID: UUID
    var sourceName: String
    var index: Int
    var title: String
    var uris: [String]
    var uriGroups: [[String]]
    var uploadDate: String
    var fileSize: String
    var platform: String?
    var tags: [String]
    var filePassword: String?
    var defaultCommandArgs: String?
    var shop: String?
    var objectId: String?

    var id: String { sourceID.uuidString + "#" + String(index) }
    var displayTitle: String { title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Untitled" : title.trimmingCharacters(in: .whitespacesAndNewlines) }

    var magnets: [String] {
        var seen = Set<String>()
        return (uris + uriGroups.flatMap { $0 }).filter { uri in
            guard uri.lowercased().hasPrefix("magnet:") else { return false }
            return seen.insert(uri).inserted
        }
    }

    /// Every link in this feed entry, including every torrent/magnet and every
    /// hoster or direct URL. Split-archive groups count as one selectable link.
    var links: [HydraDownloadLink] {
        let trimmed: (String) -> String = { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        let groups: [[String]] = uriGroups.map { $0.map(trimmed).filter { !$0.isEmpty } }.filter { $0.count > 1 }
        var groupByMember: [String: String] = [:]
        for group in groups {
            guard let first = group.first else { continue }
            for member in group where groupByMember[member] == nil { groupByMember[member] = first }
        }
        var result: [HydraDownloadLink] = []
        var seenGroups = Set<String>()
        var seenSingles = Set<String>()

        func appendLink(_ members: [String]) {
            guard let primary = members.first, !primary.isEmpty else { return }
            let kind = HydraHosterResolver.linkKind(for: primary)
            let route = HydraHosterResolver.linkRoute(for: primary)
            result.append(HydraDownloadLink(
                id: id + "#" + String(result.count),
                uri: primary,
                uris: members,
                kind: kind,
                route: route,
                sourceName: sourceName,
                address: HydraHosterResolver.addressLabel(for: primary)
            ))
        }

        for raw in uris.map(trimmed) where !raw.isEmpty {
            if let first = groupByMember[raw], let group = groups.first(where: { $0.first == first }) {
                if seenGroups.insert(first).inserted { appendLink(group) }
                continue
            }
            if seenSingles.insert(raw).inserted { appendLink([raw]) }
        }
        for group in groups {
            guard let first = group.first, seenGroups.insert(first).inserted else { continue }
            appendLink(group)
        }
        return result
    }

    /// A copy containing only the selected link (or split-archive group).
    func narrowed(to link: HydraDownloadLink) -> HydraFeedDownload {
        var copy = self
        copy.uris = link.uris
        copy.uriGroups = link.uris.count > 1 ? [link.uris] : []
        return copy
    }

    /// Direct mobile-download attempts: single http(s) files first, then split
    /// archive groups. A group's first URI may also appear in `uris`; it is not
    /// repeated as a single-file attempt.
    var directAttempts: [[String]] {
        let groups = uriGroups.filter { $0.count > 1 }
        let groupMembers = Set(groups.flatMap { $0 })
        let singles = uris.filter { Self.isDirectHTTP($0) && !groupMembers.contains($0) }
        var attempts: [[String]] = singles.map { [$0] }
        for group in groups where group.allSatisfy({ Self.isDirectHTTP($0) }) {
            attempts.append(group)
        }
        // Some feeds put split parts only in uriGroups or put an HTTP archive in
        // uris alongside a magnet; keep both forms.
        if attempts.isEmpty {
            let anyHTTP = (uris + groups.flatMap { $0 }).filter { Self.isDirectHTTP($0) }
            if !anyHTTP.isEmpty { attempts.append([anyHTTP[0]]) }
        }
        return attempts
    }

    static func isDirectHTTP(_ uri: String) -> Bool {
        let lower = uri.lowercased()
        guard lower.hasPrefix("http://") || lower.hasPrefix("https://") else { return false }
        if let path = URL(string: uri)?.path.lowercased(), path.hasSuffix(".torrent") { return false }
        return true
    }
}

/// A game shown in the Hydra tab: one or more feed entries grouped by game
/// identity / cleaned title + platform.
struct HydraGame: Identifiable, Hashable, Sendable {
    var id: String
    var title: String
    var platform: String?
    var normalizedTitle: String
    var metadataKey: String
    var downloads: [HydraFeedDownload]

    var searchQuery: String { HydraTitle.searchQuery(title) }
}

struct HydraGameMetadata: Codable, Hashable, Sendable {
    var key: String
    var shop: String?
    var objectId: String?
    var title: String?
    var coverURL: String?
    var heroURL: String?
    var description: String?
    var genres: [String] = []
    var releaseYear: Int?
    var fetchedAt = Date()
    var miss = false
}

/// A game folder extracted from a Hydra download. Until the player picks the
/// program, `libraryEntryID` is nil and the folder waits as a pending import.
struct HydraImportRecord: Codable, Identifiable, Hashable, Sendable {
    var id = UUID()
    var gameID: String
    var title: String
    var sourceName: String
    /// Relative to drive_c, e.g. "Hydra/Hades II".
    var folder: String
    var arguments: String
    var coverURL: String?
    var platform: String?
    var createdAt = Date()
    var bytes: Int64 = 0
    /// Relative to drive_c once the program was picked.
    var executable: String?
    var libraryEntryID: UUID?
    var pending: Bool { libraryEntryID == nil }
}

struct HydraTorBoxAccount: Hashable, Sendable {
    var email: String?
    var plan: String?
    var label: String {
        if let email = self.email, !email.isEmpty { return email }
        if let plan = self.plan, !plan.isEmpty { return plan }
        return "TorBox account"
    }
}

struct HydraTorBoxFile: Hashable, Sendable {
    var id: Int
    /// Relative path inside the torrent (shared root removed when possible).
    var path: String
    var size: Int64
}

struct HydraTorBoxManifest: Hashable, Sendable {
    var torrentID: Int
    var name: String
    var files: [HydraTorBoxFile]
    var totalSize: Int64
    var archiveOnly: Bool
}

enum HydraDownloadLinkKind: Hashable, Sendable {
    case torrent
    case hoster(String)
    case directFile
    case torrentFile
    case link

    var label: String {
        switch self {
        case .torrent: return "Torrent"
        case .hoster(let name): return "Hoster · \(name)"
        case .directFile: return "Direct file"
        case .torrentFile: return "Torrent file"
        case .link: return "Link"
        }
    }
}

enum HydraDownloadRoute: Hashable, Sendable {
    case torBoxTorrent
    case torBoxWeb
    case directPhone
    case unsupported

    var badgeLabel: String {
        switch self {
        case .torBoxTorrent, .torBoxWeb: return "TorBox tried"
        case .directPhone: return "Direct"
        case .unsupported: return "Not supported"
        }
    }

    var isTorBox: Bool {
        switch self {
        case .torBoxTorrent, .torBoxWeb: return true
        case .directPhone, .unsupported: return false
        }
    }

    var isSupported: Bool {
        if case .unsupported = self { return false }
        return true
    }
}

struct HydraDownloadLink: Identifiable, Hashable, Sendable {
    var id: String
    var uri: String
    var uris: [String]
    var kind: HydraDownloadLinkKind
    var route: HydraDownloadRoute
    var sourceName: String
    var address: String

    var partCount: Int { uris.count }
}

enum HydraDownloadJobState: String, Sendable {
    case queued, checking, downloading, extracting, paused, failed
}

struct HydraDownloadJob: Identifiable, Sendable {
    let id = UUID()
    var gameID: String
    var title: String
    var sourceName: String
    var download: HydraFeedDownload
    var link: HydraDownloadLink?
    var state: HydraDownloadJobState = .queued
    var doneBytes: Int64 = 0
    var totalBytes: Int64 = 0
    var bytesPerSecond: Double = 0
    var message: String?
    var provider: String?
    var folder: String?
    var pausedByBackground = false
    var resumeAvailable = false
    /// Manual "download a link" job: archives are extracted into a named folder,
    /// while non-archive files are kept directly in drive_c/Hydra.
    var isDirectLink = false
    /// Set by the staging step when the download contained an archive that was
    /// successfully unpacked (and therefore should not be kept as a loose file).
    var stagedFromArchive = false

    var fraction: Double {
        guard totalBytes > 0 else { return 0 }
        return min(1, max(0, Double(doneBytes) / Double(totalBytes)))
    }
}

enum HydraTitle {
    /// Cleaned title used to group duplicate feed entries and to search the
    /// Hydra catalogue: diacritics/case/width folded, bracketed tags removed,
    /// only letters and digits kept.
    static func normalize(_ text: String) -> String {
        var value = text.folding(options: [.diacriticInsensitive, .caseInsensitive, .widthInsensitive],
                                 locale: Locale(identifier: "en_US_POSIX")).lowercased()
        var stripped = ""
        var depth = 0
        for character in value {
            if character == "(" || character == "[" || character == "{" {
                depth += 1
            } else if character == ")" || character == "]" || character == "}" {
                if depth > 0 { depth -= 1 }
            } else if depth == 0 {
                stripped.append(character)
            }
        }
        value = stripped
        let kept = value.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }
        return String(String.UnicodeScalarView(kept))
    }

    /// The human-readable search query: bracketed repack/region tags removed
    /// but spaces and punctuation kept for Hydra's search.
    static func searchQuery(_ text: String) -> String {
        var value = ""
        var depth = 0
        for character in text {
            if character == "(" || character == "[" || character == "{" {
                depth += 1
            } else if character == ")" || character == "]" || character == "}" {
                if depth > 0 { depth -= 1 }
            } else if depth == 0 {
                value.append(character)
            }
        }
        value = value.replacingOccurrences(of: "_", with: " ")
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "-–—.")))
        if value.isEmpty { value = text }
        return String(value.prefix(200))
    }

    static func platformName(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return nil }
        switch value.lowercased() {
        case "gc", "ngc": return "gamecube"
        case "ps2": return "PlayStation 2"
        case "ps1", "psx": return "PlayStation"
        case "psp": return "PSP"
        case "nds", "ds": return "Nintendo DS"
        case "gba": return "Game Boy Advance"
        case "snes": return "SNES"
        case "nes": return "NES"
        case "n64": return "Nintendo 64"
        default: return value
        }
    }
}

enum HydraFormat {
    /// "1.5 GB", "700 MB", "12,3 Go", or a plain byte count.
    static func bytes(_ text: String) -> Int64? {
        let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: ",", with: ".")
        if let raw = Int64(cleaned), raw >= 0 { return raw }
        let parts = cleaned.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
        guard let first = parts.first, let number = Double(first) else { return nil }
        let unit = parts.dropFirst().first?.lowercased() ?? "b"
        let multiplier: Double
        switch unit {
        case "tb", "to", "tio": multiplier = 1_099_511_627_776
        case "gb", "go", "gio": multiplier = 1_073_741_824
        case "mb", "mo", "mio": multiplier = 1_048_576
        case "kb", "ko", "kio": multiplier = 1_024
        default: multiplier = 1
        }
        return Int64(min(Double(Int64.max), max(0, number * multiplier)))
    }

    static func displayBytes(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: max(0, bytes), countStyle: .file)
    }

    static func displayDate(_ raw: String) -> String? {
        guard !raw.isEmpty else { return nil }
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = iso.date(from: raw) { return date.formatted(date: .abbreviated, time: .omitted) }
        iso.formatOptions = [.withInternetDateTime]
        if let date = iso.date(from: raw) { return date.formatted(date: .abbreviated, time: .omitted) }
        return nil
    }
}

enum HydraFiles {
    static func safeName(_ text: String, fallback: String = "game") -> String {
        let banned = CharacterSet(charactersIn: "/\\:*?\"<>|").union(.controlCharacters)
        let cleaned = String(text.unicodeScalars.map { banned.contains($0) ? "_" : Character($0) })
            .trimmingCharacters(in: CharacterSet(charactersIn: ". ").union(.whitespaces))
        guard !cleaned.isEmpty else { return fallback }
        guard cleaned.count > 120 else { return cleaned }
        let ext = (cleaned as NSString).pathExtension
        if !ext.isEmpty, ext.count < 12 {
            let suffix = "." + ext
            let stem = String(cleaned.dropLast(suffix.count).prefix(max(1, 120 - suffix.count)))
            return stem + suffix
        }
        return String(cleaned.prefix(120))
    }

    /// A safe relative path made of "/" segments below an extraction root.
    static func safeRelativePath(_ raw: String) -> String? {
        let name = raw.replacingOccurrences(of: "\\", with: "/")
        guard !name.hasPrefix("/"), !name.contains(":"), !name.contains("\u{0}") else { return nil }
        let parts = name.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        let trimmed = parts.last == "" ? Array(parts.dropLast()) : parts
        guard !trimmed.isEmpty, !trimmed.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }) else { return nil }
        return trimmed.joined(separator: "/")
    }

    static func freeSpace(at url: URL) -> Int64? {
        guard let values = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey])
        else { return nil }
        let important = values.volumeAvailableCapacityForImportantUsage
        let plain = values.volumeAvailableCapacity.map(Int64.init)
        if important == nil && plain == nil { return nil }
        return max(important ?? 0, plain ?? 0)
    }

    static func uniqueFolder(named raw: String, in root: URL) -> String {
        let fm = FileManager.default
        let base = safeName(raw, fallback: "Hydra Game")
        var candidate = base
        var n = 2
        while fm.fileExists(atPath: root.appendingPathComponent(candidate).path) {
            candidate = "\(base) (\(n))"
            n += 1
        }
        return candidate
    }

    /// Keep a non-archive direct download's filename and extension while avoiding
    /// clobbering an existing file directly in drive_c/Hydra.
    static func uniqueFileName(named raw: String, in root: URL) -> String {
        let fm = FileManager.default
        let base = safeName(raw, fallback: "Hydra File")
        let ext = (base as NSString).pathExtension
        let stem = (base as NSString).deletingPathExtension
        var candidate = base
        var n = 2
        while fm.fileExists(atPath: root.appendingPathComponent(candidate).path) {
            candidate = ext.isEmpty ? "\(stem) (\(n))" : "\(stem) (\(n)).\(ext)"
            n += 1
        }
        return candidate
    }

    static func filename(from url: URL, fallback: String) -> String {
        let decoded = url.lastPathComponent.removingPercentEncoding ?? url.lastPathComponent
        return safeName(decoded, fallback: fallback)
    }

    static func isArchiveName(_ name: String) -> Bool {
        let lower = name.lowercased()
        let exts = ["zip", "rar", "7z", "tar", "gz", "tgz", "bz2", "xz", "iso"]
        if let ext = lower.split(separator: ".").last.map(String.init) {
            if exts.contains(ext) { return true }
            // Split volumes: .001, .002, ..., .r00, .r01, .z01, ...
            if ext.count == 3, ext.allSatisfy({ $0.isNumber }) { return true }
            if ext.count == 3, ext.hasPrefix("r") || ext.hasPrefix("z"), ext.dropFirst().allSatisfy({ $0.isNumber }) { return true }
        }
        if lower.hasSuffix(".tar.gz") || lower.hasSuffix(".tar.bz2") || lower.hasSuffix(".tar.xz") { return true }
        return false
    }

    static func looksLikeArchive(_ url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        let head = (try? handle.read(upToCount: 512)) ?? Data()
        if head.starts(with: [0x50, 0x4B, 0x03, 0x04]) || head.starts(with: [0x50, 0x4B, 0x05, 0x06]) { return true }
        if head.starts(with: [0x52, 0x61, 0x72, 0x21, 0x1A, 0x07]) { return true }
        if head.starts(with: [0x37, 0x7A, 0xBC, 0xAF, 0x27, 0x1C]) { return true }
        if head.starts(with: [0x1F, 0x8B]) || head.starts(with: [0x42, 0x5A, 0x68]) || head.starts(with: [0xFD, 0x37, 0x7A, 0x58, 0x5A]) { return true }
        let prefix = String(decoding: head.prefix(265), as: UTF8.self)
        if prefix.hasPrefix("ustar") { return true }
        return isArchiveName(url.lastPathComponent)
    }
}

/// Small JSON readers so responses from Hydra/TorBox can be parsed defensively.
enum HydraJSON {
    static func object(_ data: Data) -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    static func string(_ value: Any?) -> String? {
        switch value {
        case let string as String: return string
        case let number as NSNumber: return number.stringValue
        default: return nil
        }
    }

    static func int64(_ value: Any?) -> Int64? {
        switch value {
        case let number as NSNumber: return number.int64Value
        case let string as String: return Int64(string)
        default: return nil
        }
    }

    static func int(_ value: Any?) -> Int? {
        int64(value).map(Int.init)
    }

    static func double(_ value: Any?) -> Double? {
        switch value {
        case let number as NSNumber: return number.doubleValue
        case let string as String: return Double(string)
        default: return nil
        }
    }

    static func bool(_ value: Any?) -> Bool? {
        switch value {
        case let number as NSNumber: return number.boolValue
        case let string as String:
            switch string.lowercased() {
            case "true", "1", "yes": return true
            case "false", "0", "no": return false
            default: return nil
            }
        default: return nil
        }
    }

    static func strings(_ value: Any?) -> [String] {
        (value as? [Any])?.compactMap(string) ?? []
    }
}

enum HydraFeed {
    struct Parsed {
        var name: String?
        var downloads: [HydraFeedDownload]
    }

    static func parse(_ data: Data, sourceID: UUID, fallbackName: String) throws -> Parsed {
        guard data.count <= 64 << 20, let object = HydraJSON.object(data) else {
            throw HydraError.badSource("the source file is not valid JSON")
        }
        guard let rawDownloads = object["downloads"] as? [Any] else {
            throw HydraError.badSource("the source has no downloads list")
        }
        let name = (HydraJSON.string(object["name"]) ?? fallbackName).trimmingCharacters(in: .whitespacesAndNewlines)
        let sourceName = name.isEmpty ? fallbackName : name
        var downloads: [HydraFeedDownload] = []
        for (index, raw) in rawDownloads.enumerated() {
            try Task.checkCancellation()
            guard let entry = raw as? [String: Any] else { continue }
            guard let title = HydraJSON.string(entry["title"])?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty else { continue }
            let uris = HydraJSON.strings(entry["uris"])
            var groups: [[String]] = []
            if let rawGroups = entry["uriGroups"] as? [Any] {
                for rawGroup in rawGroups {
                    guard let group = rawGroup as? [Any] else { continue }
                    let parts = group.compactMap(HydraJSON.string).filter { !$0.isEmpty }
                    let unique = Set(parts)
                    if parts.count > 1, unique.count == parts.count { groups.append(parts) }
                }
            }
            var normalizedURIs = uris.filter { !$0.isEmpty }
            // Some feeds list split groups only in uriGroups; expose their first
            // part in uris like Hydra's own normalizer does.
            for group in groups where !normalizedURIs.contains(group[0]) { normalizedURIs.append(group[0]) }
            guard !normalizedURIs.isEmpty || !groups.isEmpty else { continue }
            let platformRaw = HydraJSON.string(entry["platform"])?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let platformLower = platformRaw?.lowercased() ?? ""
            let platform: String? = platformLower.isEmpty ? nil : (platformLower == "gc" || platformLower == "ngc" ? "gamecube" : platformLower)
            let tags = HydraJSON.strings(entry["tags"])
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            let shop = HydraJSON.string(entry["shop"])?.trimmingCharacters(in: .whitespacesAndNewlines)
            let objectId = HydraJSON.string(entry["objectId"])?.trimmingCharacters(in: .whitespacesAndNewlines)
            let hasValidShop = !(shop ?? "").isEmpty && !(objectId ?? "").isEmpty
            downloads.append(HydraFeedDownload(
                sourceID: sourceID,
                sourceName: sourceName,
                index: index,
                title: title,
                uris: normalizedURIs,
                uriGroups: groups,
                uploadDate: HydraJSON.string(entry["uploadDate"]) ?? "",
                fileSize: HydraJSON.string(entry["fileSize"]) ?? "",
                platform: platform?.isEmpty == true ? nil : platform,
                tags: Array(tags.prefix(10)),
                filePassword: HydraJSON.string(entry["filePassword"]).flatMap { $0.isEmpty ? nil : $0 },
                defaultCommandArgs: HydraJSON.string(entry["defaultCommandArgs"]).flatMap { $0.isEmpty ? nil : $0 },
                shop: hasValidShop ? shop : nil,
                objectId: hasValidShop ? objectId : nil
            ))
        }
        return Parsed(name: name.isEmpty ? nil : name, downloads: downloads)
    }
}
