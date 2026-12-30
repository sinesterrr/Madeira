// SPDX-License-Identifier: GPL-3.0-or-later
// Fork-only Luaing network/install helpers: LuaTools Discord bot-code auth,
// Steam store search, LuaTools manifest API, BetterSteamTools download and
// writing the Lua/manifest files into Madeira's Wine Steam prefix.

import Foundation
import CryptoKit

enum LuaingClient {
    static let apiBase = "https://lua.tools"
    static let supabaseBase = "https://db.lua.tools"
    static let supabaseAnonKey = "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJpYXQiOjE3NzYwMzkzNzYsImV4cCI6MTg5MzQ1NjAwMCwicm9sZSI6ImFub24iLCJpc3MiOiJzdXBhYmFzZSJ9.f_-K38u3odjltP-g_67FVmG32Vg-_-k-lNBvIaVUVBM"
    static let sourceBackend = "http://167.235.229.108"
    static let sourceUserAgent = "secretgoonpoon"
    static let clientUserAgent = "LuaToolsGui/1.0 (Madeira Luaing)"

    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 180
        return URLSession(configuration: config)
    }()

    private struct APIErrorBody: Decodable { let error: String? }

    private static func check(_ data: Data, _ response: URLResponse, label: String) throws -> Data {
        guard let http = response as? HTTPURLResponse else {
            throw LuaingError.badResponse("\(label): no HTTP response")
        }
        guard (200..<300).contains(http.statusCode) else {
            var detail = ""
            if let body = try? JSONDecoder().decode(APIErrorBody.self, from: data), let error = body.error, !error.isEmpty {
                detail = error
            } else if let text = String(data: data, encoding: .utf8), !text.isEmpty {
                detail = String(text.prefix(240))
            }
            if http.statusCode == 401 { throw LuaingError.notSignedIn }
            throw LuaingError.message("\(label) failed (HTTP \(http.statusCode))\(detail.isEmpty ? "" : ": \(detail)")")
        }
        return data
    }

    private static func perform(_ request: URLRequest, label: String) async throws -> Data {
        do {
            let (data, response) = try await session.data(for: request)
            return try check(data, response, label: label)
        } catch let error as LuaingError {
            throw error
        } catch {
            throw LuaingError.message("\(label) failed: \(error.localizedDescription)")
        }
    }

    private static func postJSON(_ url: URL, body: [String: Any], headers: [String: String] = [:], label: String) async throws -> Data {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(clientUserAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        for (key, value) in headers { request.setValue(value, forHTTPHeaderField: key) }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        return try await perform(request, label: label)
    }

    private static func get(_ url: URL, headers: [String: String] = [:], label: String, timeout: TimeInterval = 30) async throws -> Data {
        var request = URLRequest(url: url)
        request.timeoutInterval = timeout
        request.setValue(clientUserAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        for (key, value) in headers { request.setValue(value, forHTTPHeaderField: key) }
        return try await perform(request, label: label)
    }

    // MARK: Auth

    private struct RedeemResponse: Decodable {
        let token: String?
        let tokenHash: String?
        enum CodingKeys: String, CodingKey { case token, tokenHash = "token_hash" }
    }

    private struct SupabaseUser: Decodable {
        let email: String?
    }

    private struct SupabaseSession: Decodable {
        let accessToken: String
        let refreshToken: String?
        let expiresIn: Double?
        let user: SupabaseUser?
        enum CodingKeys: String, CodingKey {
            case accessToken = "access_token"
            case refreshToken = "refresh_token"
            case expiresIn = "expires_in"
            case user
        }

        func model(email fallback: String? = nil) -> LuaingSession {
            LuaingSession(accessToken: accessToken,
                          refreshToken: refreshToken ?? "",
                          expiresAt: Date().addingTimeInterval(max(60, expiresIn ?? 3600)),
                          email: user?.email ?? fallback)
        }
    }

    static func signIn(code rawCode: String) async throws -> LuaingSession {
        let code = rawCode.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard code.count >= 4 else { throw LuaingError.message("Enter the code from LuaTools Discord.") }
        let redeemURL = URL(string: "\(apiBase)/api/auth/code/redeem")!
        let redeemData = try await postJSON(redeemURL, body: ["code": code], label: "LuaTools code redeem")
        let redeem = try JSONDecoder().decode(RedeemResponse.self, from: redeemData)
        guard let token = redeem.token ?? redeem.tokenHash, !token.isEmpty else {
            throw LuaingError.badResponse("LuaTools did not return a login token.")
        }
        let verifyURL = URL(string: "\(supabaseBase)/auth/v1/verify")!
        let verifyData = try await postJSON(verifyURL, body: ["type": "magiclink", "token_hash": token],
                                            headers: ["apikey": supabaseAnonKey], label: "LuaTools login verify")
        let verified = try JSONDecoder().decode(SupabaseSession.self, from: verifyData)
        let model = verified.model()
        LuaingAuthStore.save(model)
        return model
    }

    static func refresh(_ session current: LuaingSession) async throws -> LuaingSession {
        let refreshURL = URL(string: "\(supabaseBase)/auth/v1/token?grant_type=refresh_token")!
        let data = try await postJSON(refreshURL, body: ["refresh_token": current.refreshToken],
                                      headers: ["apikey": supabaseAnonKey], label: "LuaTools session refresh")
        let refreshed = try JSONDecoder().decode(SupabaseSession.self, from: data)
        let model = LuaingSession(accessToken: refreshed.accessToken,
                                  refreshToken: refreshed.refreshToken ?? current.refreshToken,
                                  expiresAt: Date().addingTimeInterval(max(60, refreshed.expiresIn ?? 3600)),
                                  email: refreshed.user?.email ?? current.email)
        LuaingAuthStore.save(model)
        return model
    }

    static func validSession() async throws -> LuaingSession {
        guard let stored = LuaingAuthStore.load(), !stored.refreshToken.isEmpty else {
            throw LuaingError.notSignedIn
        }
        if stored.expiresAt.timeIntervalSinceNow > 120 { return stored }
        return try await refresh(stored)
    }

    // MARK: Steam search / details

    private struct SteamSearchResponse: Decodable {
        struct Item: Decodable, Identifiable {
            let id: Int
            let name: String
            let tiny_image: String?
        }
        let items: [Item]?
    }

    static func searchSteam(_ query: String) async throws -> [LuaingSearchResult] {
        var components = URLComponents(string: "https://store.steampowered.com/api/storesearch/")!
        components.queryItems = [
            URLQueryItem(name: "term", value: query),
            URLQueryItem(name: "l", value: "english"),
            URLQueryItem(name: "cc", value: "US"),
        ]
        guard let url = components.url else { throw LuaingError.message("The search text is not valid.") }
        let data = try await get(url, label: "Steam search", timeout: 15)
        let decoded = try JSONDecoder().decode(SteamSearchResponse.self, from: data)
        return (decoded.items ?? []).map { item in
            let icon = item.tiny_image.flatMap { URL(string: $0) }
            let cover = URL(string: "https://cdn.cloudflare.steamstatic.com/steam/apps/\(item.id)/library_600x900.jpg")
            return LuaingSearchResult(id: item.id, name: item.name, iconURL: icon, coverURL: cover)
        }
    }

    // MARK: LuaTools sources / manifests

    static func sources(appID: Int) async -> [String] {
        var request = URLRequest(url: URL(string: "\(sourceBackend)/check_apis?appid=\(appID)")!)
        request.timeoutInterval = 8
        request.setValue(sourceUserAgent, forHTTPHeaderField: "User-Agent")
        guard let (data, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              let statuses = try? JSONDecoder().decode([String: String].self, from: data) else {
            return ["Luie"]
        }
        var names = statuses.keys.filter { key in
            statuses[key]?.lowercased() == "available" && !key.lowercased().contains("sadie") && !key.lowercased().contains("hubcap")
        }
        if names.isEmpty { names = ["Luie"] }
        if let luie = names.firstIndex(where: { $0.lowercased() == "luie" }) {
            names.remove(at: luie)
            names.insert("Luie", at: 0)
        }
        return names
    }

    static func downloadLuaPack(appID: Int, source: String, gameName: String, token: String) async throws -> LuaingLuaPack {
        var components = URLComponents(string: "\(apiBase)/api/manifest/download")!
        var items = [
            URLQueryItem(name: "appid", value: String(appID)),
            URLQueryItem(name: "source", value: source),
        ]
        if !gameName.isEmpty { items.append(URLQueryItem(name: "game_name", value: gameName)) }
        components.queryItems = items
        guard let url = components.url else { throw LuaingError.message("The LuaTools link is not valid.") }
        let data = try await get(url, headers: ["Authorization": "Bearer \(token)"], label: "LuaTools manifest download", timeout: 120)
        if data.count >= 4, data.starts(with: [0x50, 0x4b, 0x03, 0x04]) {
            return try unzipPack(data)
        }
        guard let text = String(data: data, encoding: .utf8), !text.isEmpty else {
            throw LuaingError.badResponse("LuaTools returned an empty manifest.")
        }
        if text.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("{") {
            if let body = try? JSONDecoder().decode(APIErrorBody.self, from: data), let error = body.error {
                throw LuaingError.message(error)
            }
        }
        return LuaingLuaPack(luaText: text, manifestFiles: [:])
    }

    private static func unzipPack(_ data: Data) throws -> LuaingLuaPack {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent("luaing-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: base) }
        let zip = base.appendingPathComponent("pack.zip")
        try data.write(to: zip, options: .atomic)
        let out = base.appendingPathComponent("out", isDirectory: true)
        _ = try ItchArchive.unpackAny(zip, to: out)
        var luaText: String?
        var manifests: [String: Data] = [:]
        if let walker = fm.enumerator(at: out, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles]) {
            for case let file as URL in walker {
                let name = file.lastPathComponent
                let lower = name.lowercased()
                guard lower.hasSuffix(".lua") || lower.hasSuffix(".manifest") else { continue }
                let bytes = try Data(contentsOf: file)
                if lower.hasSuffix(".lua") {
                    if luaText == nil, let text = String(data: bytes, encoding: .utf8) { luaText = text }
                } else {
                    manifests[name] = bytes
                }
            }
        }
        guard let luaText, !luaText.isEmpty else {
            throw LuaingError.badResponse("The downloaded pack contains no .lua file.")
        }
        return LuaingLuaPack(luaText: luaText, manifestFiles: manifests)
    }

    static func fetchManifest(depotID: UInt32, manifestID: UInt64, token: String) async throws -> Data {
        let url = URL(string: "\(apiBase)/api/givemethemanifestpunk/\(depotID)/\(manifestID)")!
        return try await get(url, headers: ["Authorization": "Bearer \(token)"], label: "LuaTools manifest \(depotID)", timeout: 90)
    }

    // MARK: Steam prefix files

    static var steamRoot: URL {
        LibraryModel.drive.appendingPathComponent("Program Files (x86)/Steam", isDirectory: true)
    }

    static func requireSteamRoot() throws -> URL {
        let root = steamRoot
        let fm = FileManager.default
        guard fm.fileExists(atPath: root.appendingPathComponent("steam.exe").path) ||
                fm.fileExists(atPath: root.appendingPathComponent("steamclient64.dll").path) else {
            throw LuaingError.message("Madeira's Wine Steam folder is not ready yet. Open Steam once from Madeira, then try again.")
        }
        return root
    }

    static func writeLuaFiles(pack: LuaingLuaPack, appID: Int, manifests: [String: Data]) throws {
        let root = try requireSteamRoot()
        let fm = FileManager.default
        let plugDir = root.appendingPathComponent("config/stplug-in", isDirectory: true)
        let depotDir = root.appendingPathComponent("depotcache", isDirectory: true)
        try fm.createDirectory(at: plugDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: depotDir, withIntermediateDirectories: true)
        try Data(pack.luaText.utf8).write(to: plugDir.appendingPathComponent("\(appID).lua"), options: .atomic)
        for (name, data) in manifests {
            let safe = (name as NSString).lastPathComponent
            guard !safe.isEmpty, safe.lowercased().hasSuffix(".manifest") else { continue }
            try data.write(to: depotDir.appendingPathComponent(safe), options: .atomic)
        }
        SteamLog.event("[luaing] wrote lua app=\(appID) manifests=\(manifests.count) to \(root.lastPathComponent)")
    }

    static func ensureWineOverride() {
        let key = "env.WINEDLLOVERRIDES"
        let existing = MadeiraConfig.get(key) ?? ""
        var entries = existing.split(separator: ";").map { String($0).trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        entries.removeAll { item in
            let lower = item.lowercased()
            return lower.hasPrefix("dwmapi=") || lower.hasPrefix("xinput1_4=")
        }
        entries.append("dwmapi=n,b")
        entries.append("xinput1_4=n,b")
        MadeiraConfig.set(key, entries.joined(separator: ";"))
        SteamLog.event("[luaing] wine override enabled for dwmapi/xinput1_4")
    }

    static func ensureOpenSteamToolConfig(root: URL) throws {
        let fm = FileManager.default
        let url = root.appendingPathComponent("opensteamtool.toml")
        if !fm.fileExists(atPath: url.path) {
            try "[lua]\npaths = [\"config/stplug-in\"]\n".write(to: url, atomically: true, encoding: .utf8)
            return
        }
        let text = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
        if text.lowercased().contains("config/stplug-in") || text.lowercased().contains("config\\stplug-in") { return }
        var lines = text.components(separatedBy: "\n")
        if let header = lines.firstIndex(where: { line in
            let t = line.trimmingCharacters(in: .whitespaces)
            return !t.hasPrefix("#") && t.hasPrefix("[lua]")
        }) {
            var end = lines.count
            if header + 1 < lines.count {
                for index in (header + 1)..<lines.count {
                    let t = lines[index].trimmingCharacters(in: .whitespaces)
                    if !t.hasPrefix("#") && t.hasPrefix("[") { end = index; break }
                }
            }
            if let pathsIndex = ((header + 1)..<max(header + 1, end)).first(where: { index in
                lines[index].trimmingCharacters(in: .whitespaces).hasPrefix("paths")
            }) {
                var close = pathsIndex
                while close < end && !lines[close].contains("]") { close += 1 }
                if close < end, let bracket = lines[close].lastIndex(of: "]") {
                    let before = String(lines[close][..<bracket]).trimmingCharacters(in: .whitespaces)
                    let insertion = before.hasSuffix("[") ? " \"config/stplug-in\"" : ", \"config/stplug-in\""
                    lines[close] = before + insertion + String(lines[close][bracket...])
                } else {
                    lines.insert("paths = [\"config/stplug-in\"]", at: header + 1)
                }
            } else {
                lines.insert("paths = [\"config/stplug-in\"]", at: header + 1)
            }
            try lines.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
            return
        }
        let appended = (text.hasSuffix("\n") ? text : text + "\n") + "\n[lua]\npaths = [\"config/stplug-in\"]\n"
        try appended.write(to: url, atomically: true, encoding: .utf8)
    }

    // MARK: BetterSteamTools unlocker

    private struct UpdateManifest {
        let version: String
        let sha256: String
    }

    private static func parseUpdateManifest(_ text: String) -> UpdateManifest? {
        var version = ""
        var sha = ""
        for rawLine in text.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, !line.hasPrefix("#"), let eq = line.firstIndex(of: "=") else { continue }
            let key = String(line[..<eq]).trimmingCharacters(in: .whitespaces).lowercased()
            let value = String(line[line.index(after: eq)...]).trimmingCharacters(in: .whitespaces)
                .trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
            if key == "version" { version = value }
            if key == "sha256" { sha = value.lowercased() }
        }
        guard !version.isEmpty, !sha.isEmpty else { return nil }
        return UpdateManifest(version: version, sha256: sha)
    }

    static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func installBetterSteamTools(progress: @escaping (String) -> Void = { _ in }) async throws {
        let root = try requireSteamRoot()
        progress("Checking BetterSteamTools update…")
        let infoURL = URL(string: "https://raw.githubusercontent.com/madoiscool/BetterSteamTools/refs/heads/updates/opensteamtool/latest.toml")!
        let infoData = try await get(infoURL, label: "BetterSteamTools update")
        guard let text = String(data: infoData, encoding: .utf8),
              let manifest = parseUpdateManifest(text) else {
            throw LuaingError.badResponse("Could not read the BetterSteamTools update manifest.")
        }
        let zipName = "OpenSteamTool-\(manifest.version)-Release.zip"
        guard let zipURL = URL(string: "https://github.com/madoiscool/BetterSteamTools/releases/download/\(manifest.version)/\(zipName)") else {
            throw LuaingError.message("The BetterSteamTools download link is invalid.")
        }
        progress("Downloading BetterSteamTools \(manifest.version)…")
        let zipData = try await get(zipURL, label: "BetterSteamTools download", timeout: 120)
        let fm = FileManager.default
        let temp = fm.temporaryDirectory.appendingPathComponent("luaing-bst-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: temp, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: temp) }
        let zipFile = temp.appendingPathComponent(zipName)
        try zipData.write(to: zipFile, options: .atomic)
        let extracted = temp.appendingPathComponent("out", isDirectory: true)
        _ = try ItchArchive.unpackAny(zipFile, to: extracted)
        let names = ["dwmapi.dll", "xinput1_4.dll", "OpenSteamTool.dll"]
        for name in names {
            guard let source = findFile(named: name, under: extracted) else {
                throw LuaingError.badResponse("BetterSteamTools zip is missing \(name).")
            }
            let bytes = try Data(contentsOf: source)
            if name == "OpenSteamTool.dll", sha256Hex(bytes) != manifest.sha256 {
                throw LuaingError.badResponse("BetterSteamTools OpenSteamTool.dll failed its checksum.")
            }
            let dest = root.appendingPathComponent(name)
            try bytes.write(to: dest, options: .atomic)
        }
        try ensureOpenSteamToolConfig(root: root)
        ensureWineOverride()
        SteamLog.event("[luaing] BetterSteamTools \(manifest.version) installed")
        progress("BetterSteamTools \(manifest.version) installed.")
    }

    private static func findFile(named: String, under root: URL) -> URL? {
        let fm = FileManager.default
        guard let walker = fm.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles]) else { return nil }
        for case let file as URL in walker where file.lastPathComponent.caseInsensitiveCompare(named) == .orderedSame {
            return file
        }
        return nil
    }
}
