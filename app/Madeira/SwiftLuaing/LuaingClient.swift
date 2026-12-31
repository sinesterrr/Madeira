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
    static let fallbackSources = ["Luie", "Ryuu", "TwentyTwo Cloud", "Sushi", "Skyflare"]
    static let hubcapSource = "Hubcap"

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

    private static func postJSONRaw(_ url: URL, body: [String: Any], headers: [String: String] = [:], label: String) async throws -> (Data, Int) {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(clientUserAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        for (key, value) in headers { request.setValue(value, forHTTPHeaderField: key) }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else { throw LuaingError.badResponse("\(label): no HTTP response") }
            return (data, http.statusCode)
        } catch let error as LuaingError {
            throw error
        } catch {
            throw LuaingError.message("\(label) failed: \(error.localizedDescription)")
        }
    }

    private static func get(_ url: URL, headers: [String: String] = [:], label: String, timeout: TimeInterval = 30, accept: String = "application/json") async throws -> Data {
        var request = URLRequest(url: url)
        request.timeoutInterval = timeout
        request.setValue(clientUserAgent, forHTTPHeaderField: "User-Agent")
        request.setValue(accept, forHTTPHeaderField: "Accept")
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

    static func refresh(_ current: LuaingSession) async throws -> LuaingSession {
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
        request.timeoutInterval = 5
        request.setValue(sourceUserAgent, forHTTPHeaderField: "User-Agent")
        guard let (data, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              let statuses = try? JSONDecoder().decode([String: String].self, from: data) else {
            return fallbackSources
        }
        var names = statuses.keys.filter { key in
            statuses[key]?.lowercased() == "available" && !key.lowercased().contains("sadie") && !key.lowercased().contains("hubcap")
        }
        for name in fallbackSources where !names.contains(where: { $0.caseInsensitiveCompare(name) == .orderedSame }) {
            names.append(name)
        }
        if let luie = names.firstIndex(where: { $0.caseInsensitiveCompare("Luie") == .orderedSame }) {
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

    static func downloadHubcapPack(appID: Int, key: String) async throws -> LuaingLuaPack {
        var components = URLComponents(string: "https://hubcapmanifest.com/api/v1/manifest/\(appID)")!
        components.queryItems = [URLQueryItem(name: "api_key", value: key)]
        guard let url = components.url else { throw LuaingError.message("The Hubcap link is not valid.") }
        let data = try await get(url, label: "Hubcap manifest", timeout: 180, accept: "*/*")
        if data.count >= 4, data.starts(with: [0x50, 0x4b, 0x03, 0x04]) {
            return try unzipPack(data)
        }
        if let text = String(data: data, encoding: .utf8), !text.isEmpty {
            if text.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("{") {
                if let body = try? JSONDecoder().decode(APIErrorBody.self, from: data), let error = body.error {
                    throw LuaingError.message("Hubcap: \(error)")
                }
            }
        }
        throw LuaingError.badResponse("Hubcap returned no manifest.")
    }

    private static func isHubcapSource(_ name: String) -> Bool {
        let lower = name.lowercased()
        return lower.contains("hubcap") || lower.contains("sadie")
    }

    /// Try the preferred source first, then the other known LuaTools sources and
    /// the user's Hubcap key (if configured). Returns the pack and the source
    /// that actually worked (saved for future update checks).
    static func downloadLuaPackAuto(appID: Int, preferred: String?, gameName: String, token: String) async throws -> (pack: LuaingLuaPack, source: String) {
        var candidates: [String] = []
        func add(_ name: String) {
            let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !clean.isEmpty, clean.caseInsensitiveCompare("Auto") != .orderedSame else { return }
            if !candidates.contains(where: { $0.caseInsensitiveCompare(clean) == .orderedSame }) { candidates.append(clean) }
        }
        if let preferred { add(preferred) }
        if let key = LuaingKeychain.load(.hubcap), !key.isEmpty { add(hubcapSource) }
        for source in fallbackSources { add(source) }
        var errors: [String] = []
        for source in candidates {
            do {
                if isHubcapSource(source) {
                    guard let key = LuaingKeychain.load(.hubcap), !key.isEmpty else { continue }
                    let pack = try await downloadHubcapPack(appID: appID, key: key)
                    return (pack, hubcapSource)
                }
                let pack = try await downloadLuaPack(appID: appID, source: source, gameName: gameName, token: token)
                return (pack, source)
            } catch {
                errors.append("\(source): \(error.localizedDescription)")
            }
        }
        throw LuaingError.message("No manifest source worked. " + errors.prefix(3).joined(separator: " · "))
    }

    // MARK: Fixes (Denuvo / online-fix)

    static func fixListings() async throws -> (games: [LuaingFixGame], tags: [LuaingFixTag]) {
        let url = URL(string: "\(apiBase)/api/denuvo/listings")!
        let data = try await get(url, label: "LuaTools fixes", timeout: 30)
        let decoded = try JSONDecoder().decode(LuaingFixListings.self, from: data)
        return (decoded.games ?? [], decoded.tags ?? [])
    }

    static func fixes(appID: Int) async throws -> [LuaingFixItem] {
        var components = URLComponents(string: "\(apiBase)/api/denuvo/fixes")!
        components.queryItems = [URLQueryItem(name: "appid", value: String(appID))]
        guard let url = components.url else { throw LuaingError.message("The LuaTools fixes link is not valid.") }
        let data = try await get(url, label: "LuaTools fixes for \(appID)", timeout: 30)
        let decoded = try JSONDecoder().decode(LuaingFixGameDetail.self, from: data)
        return decoded.fixes ?? []
    }

    /// Ask LuaTools for a signed fix URL, then download the fix/manifest bytes.
    static func downloadFix(fixID: String, slot: String, token: String) async throws -> Data {
        var components = URLComponents(string: "\(apiBase)/api/denuvo/download")!
        components.queryItems = [
            URLQueryItem(name: "fix", value: fixID),
            URLQueryItem(name: "slot", value: slot),
        ]
        guard let url = components.url else { throw LuaingError.message("The LuaTools fix link is not valid.") }
        let data = try await get(url, headers: ["Authorization": "Bearer \(token)"], label: "LuaTools fix \(slot)", timeout: 90)
        guard let signed = try? JSONDecoder().decode(LuaingFixDownloadResponse.self, from: data),
              let link = signed.url, let fileURL = URL(string: link), !link.isEmpty else {
            if let body = try? JSONDecoder().decode(APIErrorBody.self, from: data), let error = body.error, !error.isEmpty {
                throw LuaingError.message(error)
            }
            throw LuaingError.badResponse("LuaTools did not return a fix download link.")
        }
        return try await get(fileURL, label: "Fix download", timeout: 180, accept: "*/*")
    }

    // MARK: Google Drive (CloudRedirect) / LuaCloud

    // Same public clasp OAuth client that CloudRedirect itself uses.
    static let googleClientID = "1072944905499-vm2v2i5dvn0a0d2o4ca36i1vge8cvbn0.apps.googleusercontent.com"
    static let googleClientSecret = "v6V3fKV_zWU7iw1DrpO1rknX"
    static let googleScope = "https://www.googleapis.com/auth/drive.file"

    static func googleCodeChallenge(_ verifier: String) -> String {
        let digest = SHA256.hash(data: Data(verifier.utf8))
        var out = Data(digest).base64EncodedString()
        out = out.replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        return out
    }

    static func googleAuthURL(redirectURI: String, state: String, challenge: String) -> URL? {
        var components = URLComponents(string: "https://accounts.google.com/o/oauth2/v2/auth")
        components?.queryItems = [
            URLQueryItem(name: "client_id", value: googleClientID),
            URLQueryItem(name: "redirect_uri", value: redirectURI),
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "scope", value: googleScope),
            URLQueryItem(name: "access_type", value: "offline"),
            URLQueryItem(name: "prompt", value: "consent"),
            URLQueryItem(name: "state", value: state),
            URLQueryItem(name: "code_challenge", value: challenge),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
        ]
        return components?.url
    }

    private static func formBody(_ fields: [String: String]) -> Data {
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "&+=?")
        let pairs = fields.map { entry -> String in
            let key = entry.key
            let value = entry.value
            return "\(key)=\(value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value)"
        }
        return Data(pairs.joined(separator: "&").utf8)
    }

    static func exchangeGoogleCode(code: String, redirectURI: String, verifier: String) async throws -> LuaingGoogleTokens {
        var request = URLRequest(url: URL(string: "https://oauth2.googleapis.com/token")!)
        request.httpMethod = "POST"
        request.timeoutInterval = 60
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue(clientUserAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = formBody([
            "code": code,
            "client_id": googleClientID,
            "client_secret": googleClientSecret,
            "redirect_uri": redirectURI,
            "grant_type": "authorization_code",
            "code_verifier": verifier,
        ])
        let data = try await perform(request, label: "Google Drive sign-in")
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let access = json["access_token"] as? String, !access.isEmpty,
              let refresh = json["refresh_token"] as? String, !refresh.isEmpty else {
            throw LuaingError.badResponse("Google Drive did not return a refresh token. Revoke Madeira in your Google account permissions and try again.")
        }
        let expires = Int((json["expires_in"] as? Double) ?? (json["expires_in"] as? Int).map(Double.init) ?? 3600)
        return LuaingGoogleTokens(accessToken: access, refreshToken: refresh,
                                  expiresAt: Int(Date().timeIntervalSince1970) + max(60, expires))
    }

    private static func cloudRedirectFolder() -> URL {
        let home = wineUserFolder()
        return home.appendingPathComponent("AppData/Roaming/CloudRedirect", isDirectory: true)
    }

    private static func mergeCloudRedirectConfig(provider: String, tokenPath: String) throws {
        let dir = cloudRedirectFolder()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let configFile = dir.appendingPathComponent("config.json")
        var config: [String: Any] = [:]
        if let existing = try? Data(contentsOf: configFile),
           let json = try? JSONSerialization.jsonObject(with: existing),
           let obj = json as? [String: Any] {
            config = obj
        }
        config["provider"] = provider
        config["token_path"] = tokenPath
        var paths = config["token_paths"] as? [String: Any] ?? [:]
        paths[provider] = tokenPath
        config["token_paths"] = paths
        let data = try JSONSerialization.data(withJSONObject: config, options: [.prettyPrinted, .sortedKeys])
        try data.write(to: configFile, options: .atomic)
    }

    /// Writes CloudRedirect's Google Drive token file (plain JSON is accepted as
    /// legacy plaintext) and selects the gdrive provider in config.json.
    @discardableResult
    static func applyGoogleDrive(_ tokens: LuaingGoogleTokens) throws -> String {
        guard !tokens.refreshToken.isEmpty else {
            throw LuaingError.message("Google Drive sign-in did not return a refresh token.")
        }
        let home = wineUserFolder()
        let dir = cloudRedirectFolder()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let tokenFile = dir.appendingPathComponent("google_tokens.json")
        let winCred = "C:\\users\\\(home.lastPathComponent)\\AppData\\Roaming\\CloudRedirect\\google_tokens.json"
        let obj: [String: Any] = [
            "access_token": tokens.accessToken,
            "refresh_token": tokens.refreshToken,
            "expires_at": tokens.expiresAt,
        ]
        let data = try JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys])
        try data.write(to: tokenFile, options: .atomic)
        try mergeCloudRedirectConfig(provider: "gdrive", tokenPath: winCred)
        LuaingKeychain.save(tokens.refreshToken, for: .googleDrive)
        SteamLog.event("[luaing] Google Drive CloudRedirect config written")
        return winCred
    }

    static func googleDriveConnected() -> Bool {
        let file = cloudRedirectFolder().appendingPathComponent("google_tokens.json")
        guard let data = try? Data(contentsOf: file),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let refresh = json["refresh_token"] as? String, !refresh.isEmpty else { return false }
        return true
    }

    static func activateSavedGoogleDrive() throws {
        let home = wineUserFolder()
        let file = cloudRedirectFolder().appendingPathComponent("google_tokens.json")
        guard let data = try? Data(contentsOf: file),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let refresh = json["refresh_token"] as? String, !refresh.isEmpty else {
            throw LuaingError.message("Connect Google Drive first.")
        }
        let winCred = "C:\\users\\\(home.lastPathComponent)\\AppData\\Roaming\\CloudRedirect\\google_tokens.json"
        try mergeCloudRedirectConfig(provider: "gdrive", tokenPath: winCred)
        LuaingKeychain.save(refresh, for: .googleDrive)
    }

    static func disconnectGoogleDriveTokens() {
        let file = cloudRedirectFolder().appendingPathComponent("google_tokens.json")
        try? FileManager.default.removeItem(at: file)
        LuaingKeychain.delete(.googleDrive)
    }

    static func cloudProvider() -> String {
        let file = cloudRedirectFolder().appendingPathComponent("config.json")
        guard let data = try? Data(contentsOf: file),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let provider = json["provider"] as? String else { return "" }
        return provider
    }


    static func fetchLuaCloudKey(token: String) async throws -> String {
        let url = URL(string: "\(apiBase)/api/luacloud")!
        let headers = ["Authorization": "Bearer \(token)"]
        var (data, status) = try await postJSONRaw(url, body: ["action": "show-key"], headers: headers, label: "LuaCloud key")
        if status == 404 || status == 204 {
            (data, status) = try await postJSONRaw(url, body: ["action": "create-key"], headers: headers, label: "LuaCloud key")
        }
        guard (200..<300).contains(status) else {
            if status == 401 { throw LuaingError.notSignedIn }
            var detail = ""
            if let body = try? JSONDecoder().decode(APIErrorBody.self, from: data), let error = body.error, !error.isEmpty {
                detail = error
            } else if let text = String(data: data, encoding: .utf8), !text.isEmpty {
                detail = String(text.prefix(240))
            }
            throw LuaingError.message("LuaCloud key failed (HTTP \(status))\(detail.isEmpty ? "" : ": \(detail)")")
        }
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let key = json["token"] as? String, !key.isEmpty else {
            throw LuaingError.badResponse("LuaTools did not return a LuaCloud key.")
        }
        return key
    }

    static func decodeLuaCloudKey(_ raw: String) -> (userId: String, keyId: String, secret: String)? {
        let token = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard token.hasPrefix("lc_") else { return nil }
        var b64 = String(token.dropFirst(3))
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        while b64.count % 4 != 0 { b64 += "=" }
        guard let data = Data(base64Encoded: b64),
              let text = String(data: data, encoding: .utf8) else { return nil }
        let parts = text.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 3, !parts.contains(where: { $0.isEmpty }) else { return nil }
        return (parts[0], parts[1], parts[2])
    }

    static func wineUserFolder() -> URL {
        let fm = FileManager.default
        let users = LibraryModel.drive.appendingPathComponent("users", isDirectory: true)
        var names = [NSUserName(), "mobile", "madeira"]
        if let existing = try? fm.contentsOfDirectory(atPath: users.path) {
            names.append(contentsOf: existing.filter { !$0.hasPrefix(".") })
        }
        for name in names where !name.isEmpty {
            let home = users.appendingPathComponent(name, isDirectory: true)
            if fm.fileExists(atPath: home.path) { return home }
        }
        let fallback = users.appendingPathComponent(NSUserName().isEmpty ? "mobile" : NSUserName(), isDirectory: true)
        try? fm.createDirectory(at: fallback, withIntermediateDirectories: true)
        return fallback
    }

    /// Write CloudRedirect's s3_credentials.json + config.json for the LuaCloud
    /// paste key. Plain JSON is accepted by CloudRedirect as legacy plaintext.
    @discardableResult
    static func applyLuaCloud(token: String) throws -> String {
        guard let parts = decodeLuaCloudKey(token) else {
            throw LuaingError.message("That is not a LuaCloud key (expected lc_…).")
        }
        let fm = FileManager.default
        let home = wineUserFolder()
        let dir = home.appendingPathComponent("AppData/Roaming/CloudRedirect", isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let credFile = dir.appendingPathComponent("s3_credentials.json")
        let winCred = "C:\\users\\\(home.lastPathComponent)\\AppData\\Roaming\\CloudRedirect\\s3_credentials.json"
        let cred: [String: Any] = [
            "access_key_id": parts.keyId,
            "secret_access_key": parts.secret,
            "bucket": "luacloud",
            "endpoint": "https://cloud.lua.tools",
            "region": "auto",
            "key_prefix": parts.userId,
        ]
        let credData = try JSONSerialization.data(withJSONObject: cred, options: [.prettyPrinted, .sortedKeys])
        try credData.write(to: credFile, options: .atomic)

        let configFile = dir.appendingPathComponent("config.json")
        var config: [String: Any] = [:]
        if let existing = try? Data(contentsOf: configFile),
           let json = try? JSONSerialization.jsonObject(with: existing),
           let obj = json as? [String: Any] {
            config = obj
        }
        config["provider"] = "s3"
        config["token_path"] = winCred
        var paths = config["token_paths"] as? [String: Any] ?? [:]
        paths["s3"] = winCred
        config["token_paths"] = paths
        let configData = try JSONSerialization.data(withJSONObject: config, options: [.prettyPrinted, .sortedKeys])
        try configData.write(to: configFile, options: .atomic)
        LuaingKeychain.save(token, for: .luaCloud)
        SteamLog.event("[luaing] LuaCloud config written for user \(parts.userId)")
        return parts.userId
    }

    static func currentLuaCloudUserId() -> String? {
        guard let token = LuaingKeychain.load(.luaCloud), let parts = decodeLuaCloudKey(token) else { return nil }
        let home = wineUserFolder()
        let configFile = home.appendingPathComponent("AppData/Roaming/CloudRedirect/config.json")
        guard let data = try? Data(contentsOf: configFile),
              let json = try? JSONSerialization.jsonObject(with: data),
              let obj = json as? [String: Any],
              (obj["provider"] as? String) == "s3" else { return nil }
        return parts.userId
    }

    private static func setOpenSteamToolCloudEnabled(root: URL, enabled: Bool) throws {
        let fm = FileManager.default
        let url = root.appendingPathComponent("opensteamtool.toml")
        let val = enabled ? "true" : "false"
        let text = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
        var lines = text.isEmpty ? [] : text.components(separatedBy: "\n")
        func isHeader(_ line: String) -> Bool {
            let t = line.trimmingCharacters(in: .whitespaces)
            return !t.hasPrefix("#") && t.hasPrefix("[")
        }
        if let header = lines.firstIndex(where: { line in
            let t = line.trimmingCharacters(in: .whitespaces)
            return !t.hasPrefix("#") && t.lowercased().hasPrefix("[cloud]")
        }) {
            var end = lines.count
            if header + 1 < lines.count {
                for index in (header + 1)..<lines.count where isHeader(lines[index]) { end = index; break }
            }
            if let found = ((header + 1)..<max(header + 1, end)).first(where: { index in
                lines[index].trimmingCharacters(in: .whitespaces).lowercased().hasPrefix("enabled")
            }) {
                lines[found] = "enabled = \(val)"
            } else {
                lines.insert("enabled = \(val)", at: header + 1)
            }
        } else {
            if !lines.isEmpty, !lines.last!.trimmingCharacters(in: .whitespaces).isEmpty { lines.append("") }
            lines.append("[cloud]")
            lines.append("enabled = \(val)")
        }
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        try lines.joined(separator: "\n").appending(text.isEmpty ? "\n" : (text.hasSuffix("\n") ? "" : "\n")).write(to: url, atomically: true, encoding: .utf8)
    }

    static func cloudRedirectEnabled() -> Bool {
        guard let root = try? requireSteamRoot() else { return false }
        let text = (try? String(contentsOf: root.appendingPathComponent("opensteamtool.toml"), encoding: .utf8)) ?? ""
        var inCloud = false
        for raw in text.components(separatedBy: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("[") { inCloud = !line.hasPrefix("#") && line.lowercased().hasPrefix("[cloud]"); continue }
            guard inCloud, !line.hasPrefix("#") else { continue }
            let parts = line.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
            if parts.count == 2, parts[0] == "enabled" { return parts[1] == "true" }
        }
        return false
    }

    static func installCloudRedirect(progress: @escaping (String) -> Void = { _ in }) async throws {
        let root = try requireSteamRoot()
        let fm = FileManager.default
        let bstFiles = ["dwmapi.dll", "xinput1_4.dll", "OpenSteamTool.dll"]
        if !bstFiles.allSatisfy({ fm.fileExists(atPath: root.appendingPathComponent($0).path) }) {
            try await installBetterSteamTools(progress: progress)
        } else {
            _ = patchOpenSteamToolForDock(root: root)
        }
        progress("Checking CloudRedirect release…")
        let releaseURL = URL(string: "https://api.github.com/repos/madoiscool/CloudRedirect/releases/latest")!
        let releaseData = try await get(releaseURL, label: "CloudRedirect release", accept: "application/vnd.github+json")
        guard let json = try? JSONSerialization.jsonObject(with: releaseData),
              let obj = json as? [String: Any],
              let assets = obj["assets"] as? [[String: Any]],
              let asset = assets.first(where: { ($0["name"] as? String)?.lowercased() == "cloud_redirect.dll" }),
              let urlString = asset["browser_download_url"] as? String,
              let assetURL = URL(string: urlString) else {
            throw LuaingError.badResponse("The CloudRedirect release has no cloud_redirect.dll asset.")
        }
        progress("Downloading CloudRedirect…")
        let bytes = try await get(assetURL, label: "CloudRedirect download", timeout: 120, accept: "*/*")
        if let digest = asset["digest"] as? String, digest.lowercased().hasPrefix("sha256:") {
            let wanted = String(digest.dropFirst(7)).lowercased()
            guard sha256Hex(bytes) == wanted else {
                throw LuaingError.badResponse("CloudRedirect failed its checksum.")
            }
        }
        try bytes.write(to: root.appendingPathComponent("cloud_redirect.dll"), options: .atomic)
        try ensureOpenSteamToolConfig(root: root)
        try setOpenSteamToolCloudEnabled(root: root, enabled: true)
        ensureWineOverride()
        progress("CloudRedirect installed. Restart Steam to load it.")
        SteamLog.event("[luaing] CloudRedirect installed")
    }

    static func disableCloudRedirect() throws {
        let root = try requireSteamRoot()
        try setOpenSteamToolCloudEnabled(root: root, enabled: false)
        SteamLog.event("[luaing] CloudRedirect disabled")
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

    static func steamUnlockerInstalled() -> Bool {
        guard let root = try? requireSteamRoot() else { return false }
        let fm = FileManager.default
        let names = ["dwmapi.dll", "xinput1_4.dll", "OpenSteamTool.dll", "opensteamtool.toml"]
        guard names.allSatisfy({ fm.fileExists(atPath: root.appendingPathComponent($0).path) }) else { return false }
        let override = (MadeiraConfig.get("env.WINEDLLOVERRIDES") ?? "").lowercased()
        return override.contains("dwmapi=") && override.contains("xinput1_4=")
    }

    /// OpenSteamTool's DllMain only starts its worker when the process executable is named
    /// steam.exe. Madeira Dock runs dockhost.exe, so patch its IsSteamHost() result to true
    /// in the downloaded DLL. The 13-byte sequence is the machine code in BetterSteamTools
    /// v1.1.1 around the _stricmp(name, "steam.exe") result; keep the gate version-checked.
    private static let openSteamToolHostTest = Data([
        0x85, 0xC0, 0x0F, 0x94, 0xC0, 0x48, 0x8B, 0x8C, 0x24, 0x30, 0x01, 0x00, 0x00
    ])
    private static let openSteamToolHostPatched = Data([
        0xB0, 0x01, 0x90, 0x90, 0x90, 0x48, 0x8B, 0x8C, 0x24, 0x30, 0x01, 0x00, 0x00
    ])

    /// OpenSteamTool's SteamStub AppTicket forge reads the active account's cached
    /// `userdata/<accountId>/config/localconfig.vdf` apptickets. Its GetActiveUser()
    /// refuses to return the account id unless Dock also wrote the real Steam value
    /// `ActiveProcess\Universe`; Dock only writes ActiveUser. Replace the Universe
    /// rejection path with: store ActiveUser, set Universe = "Public" in the caller's
    /// std::wstring (SSO layout), return Status::Ok, and jump to GetActiveUser's
    /// security-check epilogue. This lets OpenSteamTool forge a SteamStub ticket from
    /// the local cached ticket without patching the game executable. Exact bytes are
    /// BetterSteamTools v1.1.1; keep version-checked.
    private static let openSteamToolUniverseTest = Data([
        0x85, 0xC0, 0x74, 0x1D, 0x83, 0xE8, 0x02, 0x74, 0x9F, 0x83, 0xE8, 0x01,
        0x74, 0x9A, 0x3D, 0x8D, 0x04, 0x00, 0x00, 0x74, 0x93, 0xBB, 0x03, 0x00,
        0x00, 0x00, 0x8B, 0xC3, 0xE9, 0x7A, 0x01, 0x00, 0x00, 0x8B, 0x45, 0xD0,
        0x83, 0xF8, 0x02, 0x0F, 0x82, 0x69, 0x01, 0x00, 0x00, 0x8B, 0xD0, 0x48,
        0xD1, 0xEA, 0x45, 0x33, 0xC0, 0x48, 0x8D
    ])
    /// Earlier temporary test build of this patch (returned an empty Universe
    /// string); upgrade it in place to the Public-Universe version.
    private static let openSteamToolUniverseLegacyTest = Data([
        0x8B, 0x45, 0xD4, 0x89, 0x06, 0x33, 0xC0, 0xE9, 0x8F, 0x01, 0x00, 0x00,
        0x74, 0x9A, 0x3D, 0x8D, 0x04, 0x00, 0x00, 0x74, 0x93, 0xBB, 0x03, 0x00,
        0x00, 0x00, 0x8B, 0xC3, 0xE9, 0x7A, 0x01, 0x00, 0x00, 0x8B, 0x45, 0xD0,
        0x83, 0xF8, 0x02, 0x0F, 0x82, 0x69, 0x01, 0x00, 0x00, 0x8B, 0xD0, 0x48,
        0xD1, 0xEA, 0x45, 0x33, 0xC0, 0x48, 0x8D
    ])
    private static let openSteamToolUniversePatched = Data([
        0x8B, 0x45, 0xD4, 0x89, 0x06, 0xC7, 0x03, 0x50, 0x00, 0x75, 0x00, 0xC7,
        0x43, 0x04, 0x62, 0x00, 0x6C, 0x00, 0xC7, 0x43, 0x08, 0x69, 0x00, 0x63,
        0x00, 0xC7, 0x43, 0x0C, 0x00, 0x00, 0x00, 0x00, 0x48, 0xC7, 0x43, 0x10,
        0x06, 0x00, 0x00, 0x00, 0x48, 0xC7, 0x43, 0x18, 0x07, 0x00, 0x00, 0x00,
        0x33, 0xC0, 0xE9, 0x64, 0x01, 0x00, 0x00
    ])

    private static func patchedOpenSteamTool(_ data: Data) -> Data? {
        var patched = data
        if patched.range(of: openSteamToolHostPatched) == nil {
            guard let range = patched.range(of: openSteamToolHostTest) else { return nil }
            patched.replaceSubrange(range, with: openSteamToolHostPatched)
        }
        if patched.range(of: openSteamToolUniversePatched) == nil {
            if let range = patched.range(of: openSteamToolUniverseLegacyTest) {
                patched.replaceSubrange(range, with: openSteamToolUniversePatched)
            } else if let range = patched.range(of: openSteamToolUniverseTest) {
                patched.replaceSubrange(range, with: openSteamToolUniversePatched)
            } else {
                return nil
            }
        }
        return patched
    }

    @discardableResult
    static func patchOpenSteamToolForDock(root: URL? = nil) -> Bool {
        let fm = FileManager.default
        guard let root = root ?? (try? requireSteamRoot()) else { return false }
        let url = root.appendingPathComponent("OpenSteamTool.dll")
        guard let data = try? Data(contentsOf: url) else { return false }
        guard let patched = patchedOpenSteamTool(data) else {
            SteamLog.event("[luaing] OpenSteamTool.dll has an unknown process gate or ticket check; not patched for Dock")
            return false
        }
        if patched == data { return true }
        do {
            try patched.write(to: url, options: .atomic)
            SteamLog.event("[luaing] OpenSteamTool.dll patched to initialise in Madeira Dock and forge SteamStub tickets")
            return true
        } catch {
            SteamLog.event("[luaing] OpenSteamTool.dll patch failed: \(error.localizedDescription)")
            return false
        }
    }

    /// BetterSteamTools publishes function signatures per Steam client build. The pinned
    /// September and November 2026 clients have them; the January 2026 default does not.
    static var unlockerClientSupported: Bool {
        guard let build = SteamRuntimeFiles.installedBuild(drive: LibraryModel.drive) else { return false }
        return build.id == SteamRuntimeFiles.september.id || build.id == SteamRuntimeFiles.november.id
    }

    /// Valve ships these loose Steam-root DLLs in bins_codecs_win64 and
    /// bins_misc_win64. OpenSteamTool loads steamui.dll/video64.dll inside Dock,
    /// and their imports fail without them.
    private static let steamUICodecFiles = [
        "libavcodec-62.dll", "libavutil-60.dll", "libpyrowave-shared-1.dll",
        "libavfilter-11.dll", "libavformat-62.dll", "libswresample-6.dll",
        "libswscale-9.dll", "libusb-1.0.dll"
    ]

    static func steamUICodecsInstalled() -> Bool {
        guard let root = try? requireSteamRoot() else { return false }
        let fm = FileManager.default
        return steamUICodecFiles.allSatisfy { fm.fileExists(atPath: root.appendingPathComponent($0).path) }
    }

    private static func installSteamCodecPackages(root: URL, progress: @escaping (String) -> Void) async throws {
        let installed = SteamRuntimeFiles.installedBuild(drive: LibraryModel.drive)
        let installedWithCodecs = installed.flatMap { build in
            build.packages.contains { $0.file.hasPrefix("bins_codecs_win64.zip.") } ? build : nil
        }
        let build = installedWithCodecs ?? SteamRuntimeFiles.selected
        let packages = build.packages.filter {
            $0.file.hasPrefix("bins_codecs_win64.zip.") || $0.file.hasPrefix("bins_misc_win64.zip.")
        }
        guard packages.count == 2 else {
            throw LuaingError.message("This Steam client build has no Steam UI library packages.")
        }
        let fm = FileManager.default
        for (index, package) in packages.enumerated() {
            progress("Downloading Steam UI libraries (\(index + 1) of \(packages.count))…")
            let url = URL(string: SteamRuntimeFiles.origin + package.file)!
            let data = try await get(url, label: "Steam UI library \(package.file)", timeout: 120, accept: "*/*")
            guard data.count == package.bytes, sha256Hex(data) == package.sha256 else {
                throw LuaingError.message("A Steam UI library package failed its checksum.")
            }
            var written = 0
            try SteamRuntimeFiles.unpack(data) { name, bytes in
                let target = root.appendingPathComponent(name)
                try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                if let existing = try? Data(contentsOf: target), existing == bytes { return }
                try bytes.write(to: target, options: .atomic)
                written += 1
            }
            SteamLog.event("[luaing] Steam UI libraries: \(package.file) wrote \(written) file(s)")
        }
    }

    static func ensureBetterSteamTools(progress: @escaping (String) -> Void = { _ in }) async throws {
        if steamUnlockerInstalled() {
            let root = try requireSteamRoot()
            _ = patchOpenSteamToolForDock(root: root)
            try ensureOpenSteamToolConfig(root: root)
            ensureWineOverride()
            if !steamUICodecsInstalled() {
                try await installSteamCodecPackages(root: root, progress: progress)
            }
            return
        }
        try await installBetterSteamTools(progress: progress)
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
            var bytes = try Data(contentsOf: source)
            if name == "OpenSteamTool.dll" {
                guard sha256Hex(bytes) == manifest.sha256 else {
                    throw LuaingError.badResponse("BetterSteamTools OpenSteamTool.dll failed its checksum.")
                }
                guard let patched = patchedOpenSteamTool(bytes) else {
                    throw LuaingError.badResponse("This BetterSteamTools version cannot load inside Madeira Dock. Update Madeira Luaing.")
                }
                bytes = patched
            }
            let dest = root.appendingPathComponent(name)
            try bytes.write(to: dest, options: .atomic)
        }
        try ensureOpenSteamToolConfig(root: root)
        ensureWineOverride()
        if !steamUICodecsInstalled() {
            try await installSteamCodecPackages(root: root, progress: progress)
        }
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
