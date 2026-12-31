// SPDX-License-Identifier: GPL-3.0-or-later
// Fork-only: Google Drive sync for Steam Cloud saves of Luaing-added games.
// Valve refuses Cloud uploads for apps the signed-in account does not own
// ("Steam did not accept a save file"), so Luaing games use the Google Drive
// sign-in already stored by the Luaing tab. Files live in one visible Drive
// folder (Madeira Cloud Saves) and keep the Steam Cloud path + SHA-1 in Drive
// appProperties, so the existing save comparison, conflict choice and backups
// in SteamOwnedLibrary apply unchanged. The folder id and file ids are cached
// to keep Drive API calls to one listing per sync and avoid the shared OAuth
// project's per-minute query quota.

import Foundation
import CryptoKit

actor LuaingGoogleDriveCloud {
    static let shared = LuaingGoogleDriveCloud()

    private var cachedToken: (token: String, expiresAt: Int)?
    private var rootFolderID: String?
    private var rootFolderTokenHash: String?
    private var fileIDs: [String: String] = [:]
    private let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = 180
        return URLSession(configuration: config)
    }()

    private func formEncoded(_ text: String) -> String {
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "&+=?")
        return text.addingPercentEncoding(withAllowedCharacters: allowed) ?? text
    }

    private func errorText(_ data: Data) -> String {
        if let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if let error = object["error"] as? [String: Any], let message = error["message"] as? String { return message }
            if let description = object["error_description"] as? String { return description }
            if let error = object["error"] as? String { return error }
        }
        return String(data: data, encoding: .utf8).map { String($0.prefix(160)) } ?? ""
    }

    private func isRateLimited(_ data: Data) -> Bool {
        let text = String(data: data, encoding: .utf8)?.lowercased() ?? ""
        return text.contains("quota exceeded") || text.contains("ratelimitexceeded")
            || text.contains("userratelimitexceeded") || text.contains("rate limit exceeded")
            || text.contains("too many requests")
    }

    private func jsonObject(_ data: Data) throws -> [String: Any] {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw LuaingError.badResponse("Google Drive returned an invalid answer.")
        }
        return object
    }

    private func tokenFileURL() -> URL {
        LuaingClient.wineUserFolder()
            .appendingPathComponent("AppData/Roaming/CloudRedirect", isDirectory: true)
            .appendingPathComponent("google_tokens.json")
    }

    private func cacheFileURL() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("Madeira", isDirectory: true)
            .appendingPathComponent("luaing", isDirectory: true)
            .appendingPathComponent("google-drive.json")
    }

    private func refreshTokenValue() -> String? {
        if let data = try? Data(contentsOf: tokenFileURL()),
           let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let stored = object["refresh_token"] as? String, !stored.isEmpty {
            return stored
        }
        return LuaingKeychain.load(.googleDrive)
    }

    private func tokenHash() -> String {
        let digest = SHA256.hash(data: Data((refreshTokenValue() ?? "").utf8))
        return digest.prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    private func loadCachedRootFolder(hash: String) -> String? {
        guard let data = try? Data(contentsOf: cacheFileURL()),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let savedHash = object["tokenHash"] as? String, savedHash == hash,
              let folder = object["rootFolderID"] as? String, !folder.isEmpty else { return nil }
        return folder
    }

    private func saveCachedRootFolder(_ folder: String, hash: String) {
        let file = cacheFileURL()
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let object: [String: Any] = ["tokenHash": hash, "rootFolderID": folder]
        if let data = try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys]) {
            try? data.write(to: file, options: .atomic)
        }
    }

    private func refreshAccessToken() async throws -> String {
        guard let refreshToken = refreshTokenValue(), !refreshToken.isEmpty else {
            throw LuaingError.message("Google Drive is not connected. Open Luaing → Settings and connect Google Drive.")
        }
        var request = URLRequest(url: URL(string: "https://oauth2.googleapis.com/token")!)
        request.httpMethod = "POST"
        request.timeoutInterval = 60
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue("Madeira/1.0 (iOS; Luaing)", forHTTPHeaderField: "User-Agent")
        request.httpBody = Data([
            "client_id=\(formEncoded(LuaingClient.googleClientID))",
            "client_secret=\(formEncoded(LuaingClient.googleClientSecret))",
            "refresh_token=\(formEncoded(refreshToken))",
            "grant_type=refresh_token",
        ].joined(separator: "&").utf8)
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw LuaingError.badResponse("Google Drive sign-in did not answer.")
        }
        guard http.statusCode == 200 else {
            if http.statusCode == 400 || http.statusCode == 401 {
                throw LuaingError.message("Google Drive sign-in expired. Open Luaing → Settings and connect Google Drive again.")
            }
            throw LuaingError.message("Google Drive sign-in failed (HTTP \(http.statusCode)).")
        }
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let access = object["access_token"] as? String, !access.isEmpty else {
            throw LuaingError.badResponse("Google Drive did not return an access token.")
        }
        let expires = Int((object["expires_in"] as? Double) ?? (object["expires_in"] as? Int).map(Double.init) ?? 3600)
        let expiresAt = Int(Date().timeIntervalSince1970) + max(60, expires)
        cachedToken = (access, expiresAt)
        let file = tokenFileURL()
        var saved: [String: Any] = [
            "access_token": access,
            "refresh_token": refreshToken,
            "expires_at": expiresAt,
        ]
        if let existing = try? Data(contentsOf: file),
           let object = try? JSONSerialization.jsonObject(with: existing) as? [String: Any] {
            saved = object
            saved["access_token"] = access
            saved["refresh_token"] = refreshToken
            saved["expires_at"] = expiresAt
        }
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let data = try? JSONSerialization.data(withJSONObject: saved, options: [.prettyPrinted, .sortedKeys]) {
            try? data.write(to: file, options: .atomic)
        }
        LuaingKeychain.save(refreshToken, for: .googleDrive)
        return access
    }

    private func accessToken(force: Bool = false) async throws -> String {
        if !force, let cached = cachedToken, cached.expiresAt > Int(Date().timeIntervalSince1970) + 30 {
            return cached.token
        }
        return try await refreshAccessToken()
    }

    private func driveURL(_ path: String, query: [URLQueryItem] = []) -> URL {
        var components = URLComponents(string: "https://www.googleapis.com/drive/v3" + path)!
        if !query.isEmpty { components.queryItems = query }
        return components.url!
    }

    private func uploadURL(_ path: String, query: [URLQueryItem]) -> URL {
        var components = URLComponents(string: "https://www.googleapis.com/upload/drive/v3" + path)!
        components.queryItems = query
        return components.url!
    }

    private func send(_ url: URL, method: String = "GET", body: Data? = nil, contentType: String? = nil) async throws -> Data {
        var token = try await accessToken()
        var authRetried = false
        var rateRetries = 0
        while true {
            var request = URLRequest(url: url)
            request.httpMethod = method
            request.timeoutInterval = 90
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            request.setValue("Madeira/1.0 (iOS; Luaing)", forHTTPHeaderField: "User-Agent")
            if let contentType { request.setValue(contentType, forHTTPHeaderField: "Content-Type") }
            if let body { request.httpBody = body }
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                throw LuaingError.badResponse("Google Drive did not answer.")
            }
            if http.statusCode == 401, !authRetried {
                authRetried = true
                cachedToken = nil
                token = try await accessToken(force: true)
                continue
            }
            let detail = errorText(data)
            if (http.statusCode == 403 || http.statusCode == 429), isRateLimited(data), rateRetries < 2 {
                let delay = rateRetries == 0 ? 4 : 10
                rateRetries += 1
                try? await Task.sleep(nanoseconds: UInt64(delay) * 1_000_000_000)
                continue
            }
            guard (200..<300).contains(http.statusCode) else {
                if (http.statusCode == 403 || http.statusCode == 429), isRateLimited(data) {
                    throw LuaingError.message("Google Drive is busy (quota exceeded). Wait a minute and tap Try Again.")
                }
                throw LuaingError.message("Google Drive request failed (HTTP \(http.statusCode))\(detail.isEmpty ? "" : ": \(detail)")")
            }
            return data
        }
    }

    private func queryEscape(_ text: String) -> String {
        text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "'", with: "\\'")
    }

    private func rootFolder() async throws -> String {
        let hash = tokenHash()
        if let cached = rootFolderID, rootFolderTokenHash == hash { return cached }
        if let cached = loadCachedRootFolder(hash: hash) {
            rootFolderID = cached
            rootFolderTokenHash = hash
            return cached
        }
        let query = "name='Madeira Cloud Saves' and mimeType='application/vnd.google-apps.folder' and 'root' in parents and trashed=false"
        let listData = try await send(driveURL("/files", query: [
            URLQueryItem(name: "q", value: query),
            URLQueryItem(name: "fields", value: "files(id)"),
            URLQueryItem(name: "pageSize", value: "10"),
        ]))
        let list = try jsonObject(listData)
        if let files = list["files"] as? [[String: Any]], let first = files.first, let id = first["id"] as? String, !id.isEmpty {
            rootFolderID = id
            rootFolderTokenHash = hash
            saveCachedRootFolder(id, hash: hash)
            return id
        }
        let body: [String: Any] = [
            "name": "Madeira Cloud Saves",
            "mimeType": "application/vnd.google-apps.folder",
            "parents": ["root"],
        ]
        let bodyData = try JSONSerialization.data(withJSONObject: body)
        let created = try await send(driveURL("/files", query: [URLQueryItem(name: "fields", value: "id")]),
                                     method: "POST",
                                     body: bodyData,
                                     contentType: "application/json")
        guard let id = (try jsonObject(created))["id"] as? String, !id.isEmpty else {
            throw LuaingError.badResponse("Google Drive did not create the save folder.")
        }
        rootFolderID = id
        rootFolderTokenHash = hash
        saveCachedRootFolder(id, hash: hash)
        return id
    }

    private func driveName(accountID: UInt32, appID: Int, path: String) -> String {
        let digest = SHA256.hash(data: Data("\(accountID)|\(appID)|\(path.lowercased())".utf8))
        return digest.map { String(format: "%02x", $0) }.joined() + ".save"
    }

    private func fileKey(accountID: UInt32, appID: Int, path: String) -> String {
        "\(accountID):\(appID):\(path.lowercased())"
    }

    private func findFile(name: String, folder: String) async throws -> String? {
        let query = "name='\(queryEscape(name))' and '\(queryEscape(folder))' in parents and trashed=false"
        let data = try await send(driveURL("/files", query: [
            URLQueryItem(name: "q", value: query),
            URLQueryItem(name: "fields", value: "files(id)"),
            URLQueryItem(name: "pageSize", value: "10"),
        ]))
        let object = try jsonObject(data)
        if let files = object["files"] as? [[String: Any]], let first = files.first, let id = first["id"] as? String {
            return id
        }
        return nil
    }

    private func downloadFile(id: String) async throws -> Data {
        return try await send(driveURL("/files/\(id)", query: [URLQueryItem(name: "alt", value: "media")]))
    }

    private func parseTimestamp(_ text: String) -> UInt64 {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: text) { return UInt64(max(0, date.timeIntervalSince1970)) }
        formatter.formatOptions = [.withInternetDateTime]
        if let date = formatter.date(from: text) { return UInt64(max(0, date.timeIntervalSince1970)) }
        return 0
    }

    func listing(appID: Int, accountID: UInt32) async throws -> SteamCloudListing {
        guard accountID != 0 else { throw LuaingError.message("Steam is not signed in yet; try again.") }
        do {
            return try await listingOnce(appID: appID, accountID: accountID)
        } catch {
            if String(describing: error).contains("HTTP 404") {
                rootFolderID = nil
                rootFolderTokenHash = nil
                try? FileManager.default.removeItem(at: cacheFileURL())
                return try await listingOnce(appID: appID, accountID: accountID)
            }
            throw error
        }
    }

    private func listingOnce(appID: Int, accountID: UInt32) async throws -> SteamCloudListing {
        let root = try await rootFolder()
        var files: [SteamCloudFile] = []
        var pageToken: String?
        repeat {
            var query = [
                URLQueryItem(name: "q", value: "'\(queryEscape(root))' in parents and trashed=false and mimeType!='application/vnd.google-apps.folder'"),
                URLQueryItem(name: "fields", value: "nextPageToken,files(id,name,size,modifiedTime,appProperties)"),
                URLQueryItem(name: "pageSize", value: "1000"),
            ]
            if let pageToken, !pageToken.isEmpty { query.append(URLQueryItem(name: "pageToken", value: pageToken)) }
            let data = try await send(driveURL("/files", query: query))
            let object = try jsonObject(data)
            let children = object["files"] as? [[String: Any]] ?? []
            for child in children {
                guard let properties = child["appProperties"] as? [String: Any],
                      let rawApp = properties["steamAppID"] as? String, rawApp == String(appID),
                      let rawAccount = properties["steamAccountID"] as? String, rawAccount == String(accountID),
                      let path = properties["cloudPath"] as? String, !path.isEmpty else { continue }
                if let id = child["id"] as? String {
                    fileIDs[fileKey(accountID: accountID, appID: appID, path: path)] = id
                }
                let sizeText = child["size"] as? String ?? ""
                let size = UInt64(sizeText) ?? 0
                var sha = Data()
                if let shaHex = properties["sha1"] as? String, let decoded = LuaingLuaFile.hexData(shaHex) {
                    sha = decoded
                } else if let id = child["id"] as? String, let bytes = try? await downloadFile(id: id) {
                    sha = Data(Insecure.SHA1.hash(data: bytes))
                }
                var timestamp: UInt64 = 0
                if let raw = properties["timestamp"] as? String, let value = UInt64(raw) {
                    timestamp = value
                } else if let modified = child["modifiedTime"] as? String {
                    timestamp = parseTimestamp(modified)
                }
                files.append(SteamCloudFile(prefix: "", name: path, sha: sha, timestamp: timestamp, size: size, persistState: 0))
            }
            pageToken = object["nextPageToken"] as? String
        } while (pageToken?.isEmpty == false)
        return SteamCloudListing(changeNumber: 1, files: files)
    }

    func download(appID: Int, entry: SteamCloudEntry, accountID: UInt32) async throws -> Data {
        guard accountID != 0 else { throw LuaingError.message("Steam is not signed in yet; try again.") }
        let key = fileKey(accountID: accountID, appID: appID, path: entry.path)
        var id = fileIDs[key]
        if id == nil {
            let root = try await rootFolder()
            id = try await findFile(name: driveName(accountID: accountID, appID: appID, path: entry.path), folder: root)
        }
        guard let id else {
            throw LuaingError.message("The save file is no longer in Google Drive. Sync again.")
        }
        fileIDs[key] = id
        let data = try await downloadFile(id: id)
        if !entry.cloudSHA.isEmpty, Data(Insecure.SHA1.hash(data: data)) != entry.cloudSHA {
            throw LuaingError.message("The Google Drive save changed since it was checked. Try again.")
        }
        return data
    }

    func upload(appID: Int, path: String, data: Data, modified: UInt64, accountID: UInt32) async throws -> String {
        guard accountID != 0 else { throw LuaingError.message("Steam is not signed in yet; try again.") }
        let root = try await rootFolder()
        let key = fileKey(accountID: accountID, appID: appID, path: path)
        let existing = fileIDs[key]
        let name = driveName(accountID: accountID, appID: appID, path: path)
        let shaHex = SteamCloudPlan.hex(Data(Insecure.SHA1.hash(data: data)))
        var metadata: [String: Any] = [
            "name": name,
            "mimeType": "application/octet-stream",
            "appProperties": [
                "cloudPath": path,
                "sha1": shaHex,
                "timestamp": String(modified),
                "steamAppID": String(appID),
                "steamAccountID": String(accountID),
            ],
        ]
        if existing == nil { metadata["parents"] = [root] }
        let boundary = "MadeiraBoundary\(UUID().uuidString)"
        let metadataData = try JSONSerialization.data(withJSONObject: metadata)
        var body = Data()
        body.append("--\(boundary)\r\nContent-Type: application/json; charset=UTF-8\r\n\r\n".data(using: .utf8)!)
        body.append(metadataData)
        body.append("\r\n--\(boundary)\r\nContent-Type: application/octet-stream\r\n\r\n".data(using: .utf8)!)
        body.append(data)
        body.append("\r\n--\(boundary)--\r\n".data(using: .utf8)!)
        let url: URL
        let method: String
        if let existing {
            url = uploadURL("/files/\(existing)", query: [URLQueryItem(name: "uploadType", value: "multipart"),
                                                          URLQueryItem(name: "fields", value: "id")])
            method = "PATCH"
        } else {
            url = uploadURL("/files", query: [URLQueryItem(name: "uploadType", value: "multipart"),
                                              URLQueryItem(name: "fields", value: "id")])
            method = "POST"
        }
        let response = try await send(url, method: method, body: body, contentType: "multipart/related; boundary=\(boundary)")
        let object = try jsonObject(response)
        guard let id = object["id"] as? String, !id.isEmpty else {
            throw LuaingError.badResponse("Google Drive did not accept the save file.")
        }
        fileIDs[key] = id
        return id
    }
}
