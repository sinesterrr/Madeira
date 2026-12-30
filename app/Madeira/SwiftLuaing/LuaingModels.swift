// SPDX-License-Identifier: GPL-3.0-or-later
// Fork-only Luaing: models, LuaTools auth session storage and .lua parsing.
// The LuaTools Discord login / manifest API is the same one the Windows
// LuaTools app uses. No engine, Wine, FEX or DXMT code is touched.

import Foundation
import Security

enum LuaingError: LocalizedError {
    case message(String)
    case notSignedIn
    case steamNotSignedIn
    case badResponse(String)

    var errorDescription: String? {
        switch self {
        case .message(let text): return text
        case .notSignedIn: return "Sign in to LuaTools first."
        case .steamNotSignedIn: return "Sign in to Steam in Settings › Steam first."
        case .badResponse(let text): return text
        }
    }
}

struct LuaingSearchResult: Identifiable, Hashable {
    let id: Int
    let name: String
    let iconURL: URL?
    let coverURL: URL?

    var steamCover: URL? {
        URL(string: "https://cdn.cloudflare.steamstatic.com/steam/apps/\(id)/library_600x900.jpg")
    }
}

struct LuaingLuaDepot: Hashable {
    let depotID: UInt32
    let keyHex: String
    let manifestID: UInt64
    let size: UInt64
    let osTag: String?

    var key: Data? { LuaingLuaFile.hexData(keyHex) }
}

struct LuaingLuaFile {
    let appID: UInt32
    let depots: [LuaingLuaDepot]
    let rawText: String

    static func hexData(_ raw: String) -> Data? {
        let clean = raw.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "\"' \t\r\n"))
        guard !clean.isEmpty, clean.count % 2 == 0, clean.allSatisfy({ $0.isHexDigit }) else { return nil }
        var data = Data(capacity: clean.count / 2)
        var index = clean.startIndex
        while index < clean.endIndex {
            let next = clean.index(index, offsetBy: 2)
            guard let byte = UInt8(clean[index..<next], radix: 16) else { return nil }
            data.append(byte)
            index = next
        }
        return data
    }

    /// Reads the LuaTools / OpenSteamTool .lua format:
    ///   addappid(391540, 1, "<key>")
    ///   addappid(391541, 1, "<depot key>") -- (windows)
    ///   setManifestid(391541, "3413030246586915448", 163095879)
    /// The first addappid is the app itself. DLC sections are kept in the raw
    /// text for Steam unlocker mode but left out of a native base-game install.
    static func parse(_ text: String, fallbackAppID: UInt32?) -> LuaingLuaFile? {
        var appID: UInt32?
        var order: [UInt32] = []
        var keys: [UInt32: String] = [:]
        var osTags: [UInt32: String] = [:]
        var manifests: [UInt32: (UInt64, UInt64)] = [:]

        struct AddArgs {
            var id: UInt32
            var key: String?
        }

        func parseInt(_ raw: String) -> UInt32? {
            let clean = raw.trimmingCharacters(in: CharacterSet(charactersIn: "\"' \t\r\n"))
            return UInt32(clean)
        }
        func parseString(_ raw: String) -> String? {
            let clean = raw.trimmingCharacters(in: CharacterSet(charactersIn: "\"' \t\r\n"))
            return clean.isEmpty ? nil : clean
        }
        func parseCall(_ line: String, name: String) -> [String]? {
            guard line.hasPrefix(name + "("), line.hasSuffix(")") else { return nil }
            let start = line.index(line.startIndex, offsetBy: name.count + 1)
            let end = line.index(before: line.endIndex)
            let body = String(line[start..<end])
            var args: [String] = []
            var current = ""
            var quote: Character?
            for ch in body {
                if let q = quote {
                    current.append(ch)
                    if ch == q { quote = nil }
                } else if ch == "\"" || ch == "'" {
                    quote = ch
                    current.append(ch)
                } else if ch == "," {
                    args.append(current)
                    current = ""
                } else {
                    current.append(ch)
                }
            }
            args.append(current)
            return args
        }

        for rawLine in text.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty else { continue }
            if line.hasPrefix("--") { continue }
            let pieces = line.components(separatedBy: "--")
            let code = pieces[0].trimmingCharacters(in: .whitespaces)
            let trailing = pieces.dropFirst().joined(separator: "--").lowercased()
            guard !code.isEmpty else { continue }

            if code.hasPrefix("addappid("), let args = parseCall(code, name: "addappid"),
               let first = args.first, let id = parseInt(first) {
                if appID == nil {
                    appID = id
                    continue
                }
                guard id != appID else { continue }
                if trailing.contains("macos") || trailing.contains("linux") { continue }
                if trailing.contains("windows") { osTags[id] = "windows" }
                if args.count >= 3, let key = parseString(args[2]) {
                    keys[id] = key
                    if !order.contains(id) { order.append(id) }
                } else if !order.contains(id), keys[id] == nil {
                    // A bare addappid(id) may be followed by the keyed line; keep order only.
                    order.append(id)
                }
                continue
            }

            if code.hasPrefix("setManifestid("), let args = parseCall(code, name: "setManifestid"),
               args.count >= 2, let first = args.first, let id = parseInt(first),
               let gidString = parseString(args[1]), let gid = UInt64(gidString) {
                let size = args.count >= 3 ? (UInt64(args[2].trimmingCharacters(in: CharacterSet(charactersIn: "\"' \t\r\n"))) ?? 0) : 0
                manifests[id] = (gid, size)
            }
        }

        let resolvedApp = appID ?? fallbackAppID
        guard let resolvedApp else { return nil }
        var depots: [LuaingLuaDepot] = []
        for id in order where id != resolvedApp {
            guard let key = keys[id], let manifest = manifests[id] else { continue }
            if let os = osTags[id], os != "windows" { continue }
            depots.append(LuaingLuaDepot(depotID: id, keyHex: key, manifestID: manifest.0,
                                        size: manifest.1, osTag: osTags[id]))
        }
        return LuaingLuaFile(appID: resolvedApp, depots: depots, rawText: text)
    }

    /// A synthetic Steam product record for the native DepotDownloader.
    func steamAppInfo(name: String, installDir: String) -> SteamAppInfo {
        var info = SteamAppInfo(appID: appID)
        info.name = name
        info.installDir = installDir
        info.type = .game
        info.oslist = "windows"
        info.branch = SteamAppInfo.publicBranch
        info.depots = depots.map { depot in
            var item = SteamAppInfo.DepotInfo(depotID: depot.depotID)
            item.name = "Depot \(depot.depotID)"
            item.oslist = "windows"
            item.manifests = [SteamAppInfo.publicBranch: depot.manifestID]
            item.publicSizeBytes = depot.size
            item.publicDownloadBytes = depot.size
            return item
        }
        return info
    }
}

struct LuaingLuaPack {
    let luaText: String
    let manifestFiles: [String: Data]

    func manifestData(depotID: UInt32, manifestID: UInt64) -> Data? {
        let wanted = "\(depotID)_\(manifestID).manifest".lowercased()
        if let exact = manifestFiles.first(where: { $0.key.lowercased() == wanted })?.value { return exact }
        let depotPrefix = "\(depotID)_"
        let gid = String(manifestID)
        return manifestFiles.first(where: { entry in
            let lower = entry.key.lowercased()
            return lower.hasSuffix(".manifest") && lower.hasPrefix(depotPrefix) && lower.contains(gid)
        })?.value
    }
}

struct LuaingGoogleTokens {
    let accessToken: String
    let refreshToken: String
    let expiresAt: Int
}

struct LuaingSession: Codable {
    var accessToken: String
    var refreshToken: String
    var expiresAt: Date
    var email: String?
}

enum LuaingAuthStore {
    private static let service = "madeira.luaing.auth"
    private static let account = "session"

    static func load() -> LuaingSession? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data else { return nil }
        return try? JSONDecoder().decode(LuaingSession.self, from: data)
    }

    @discardableResult
    static func save(_ session: LuaingSession) -> Bool {
        delete()
        guard let data = try? JSONEncoder().encode(session) else { return false }
        let item: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecValueData as String: data,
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

struct LuaingAddedDepot: Codable, Hashable {
    let depotID: UInt32
    let manifestID: UInt64
    let keyHex: String
    let size: UInt64
}

/// A game added from Luaing: its LuaTools depot keys and manifest IDs, kept
/// on disk so Madeira's normal Steam library page can list it as not installed
/// and download it later through the usual Steam download sheet.
struct LuaingAddedGame: Codable, Identifiable, Hashable {
    var id: Int { Int(appID) }
    let appID: UInt32
    let name: String
    let installDir: String
    let source: String
    let addedAt: Date
    let depots: [LuaingAddedDepot]
    let luaText: String

    var steamInfo: SteamAppInfo {
        var info = SteamAppInfo(appID: appID)
        info.name = name
        info.installDir = installDir
        info.type = .game
        info.oslist = "windows"
        info.branch = SteamAppInfo.publicBranch
        info.depots = depots.map { depot in
            var item = SteamAppInfo.DepotInfo(depotID: depot.depotID)
            item.name = "Depot \(depot.depotID)"
            item.oslist = "windows"
            item.manifests = [SteamAppInfo.publicBranch: depot.manifestID]
            item.publicSizeBytes = depot.size
            item.publicDownloadBytes = depot.size
            return item
        }
        return info
    }

    var ownedGame: SteamOwnedGame { SteamOwnedGame(steamInfo) }

    func depotKeys() throws -> [UInt32: Data] {
        var result: [UInt32: Data] = [:]
        for depot in depots {
            guard let key = LuaingLuaFile.hexData(depot.keyHex) else {
                throw LuaingError.message("Depot \(depot.depotID) has an invalid key.")
            }
            result[depot.depotID] = key
        }
        return result
    }
}

struct LuaingJob: Identifiable {
    enum State: Equatable {
        case preparing
        case done
        case failed(String)
    }

    let id = UUID()
    let appID: Int
    var title: String
    var state: State = .preparing
    var message: String = ""
}

/// Small Keychain helper for Luaing's optional Hubcap API key and LuaCloud key.
enum LuaingKeychain {
    enum Secret: String {
        case hubcap = "hubcap_api_key"
        case luaCloud = "luacloud_key"
        case googleDrive = "google_drive_refresh_token"
    }

    private static let service = "madeira.luaing.secrets"

    static func load(_ secret: Secret) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: secret.rawValue,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data,
              let text = String(data: data, encoding: .utf8),
              !text.isEmpty else { return nil }
        return text
    }

    @discardableResult
    static func save(_ text: String, for secret: Secret) -> Bool {
        delete(secret)
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, let data = clean.data(using: .utf8) else { return clean.isEmpty }
        let item: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: secret.rawValue,
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
            kSecAttrSynchronizable as String: false,
        ]
        return SecItemAdd(item as CFDictionary, nil) == errSecSuccess
    }

    static func delete(_ secret: Secret) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: secret.rawValue,
        ]
        SecItemDelete(query as CFDictionary)
    }
}

// ── LuaTools Fixes (Denuvo / online-fix) ──────────────────────────

struct LuaingFixTag: Codable, Hashable, Identifiable {
    let id: String
    let name: String
    let slug: String
    let color: String?
}

struct LuaingFixGame: Codable, Hashable, Identifiable {
    let appid: String
    let name: String
    let header_image: String?
    let fixCount: Int
    let tags: [LuaingFixTag]?

    var id: String { appid }
    var appID: Int { Int(appid) ?? 0 }
    var coverURL: URL? { header_image.flatMap { URL(string: $0) } }
    var tagIDs: [String] { (tags ?? []).map(\.id) }
}

struct LuaingFixListings: Codable {
    let games: [LuaingFixGame]?
    let tags: [LuaingFixTag]?
}

struct LuaingFixItem: Codable, Hashable, Identifiable {
    let id: String
    let title: String
    let description: String?
    let tags: [LuaingFixTag]?
    let hasManifest: Bool?
    let hasFix: Bool?
    let manifestFilename: String?
    let fixFilename: String?
    let createdAt: String?

    var manifestAvailable: Bool { hasManifest ?? false }
    var fixAvailable: Bool { hasFix ?? false }
    var tagList: [LuaingFixTag] { tags ?? [] }
}

struct LuaingFixGameDetail: Codable {
    let appid: String?
    let name: String?
    let header_image: String?
    let fixes: [LuaingFixItem]?
}

struct LuaingFixDownloadResponse: Codable {
    let url: String?
}

struct LuaingFixRecord: Codable {
    struct Entry: Codable {
        let relativePath: String
        let action: String
        let backupPath: String?
        let hashAfter: String?
        let hashBefore: String?
    }

    let appId: Int
    let fixId: String
    let appliedAt: String
    let files: [Entry]
}
