// SPDX-License-Identifier: GPL-3.0-or-later
// Fork-only Hydra store: Hydra catalogue/artwork metadata and TorBox client.

import Foundation
import CryptoKit

enum HydraAPI {
    static let base = "https://api.hydralauncher.gg"
    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 20
        config.timeoutIntervalForResource = 30
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: config)
    }()

    static func metadataKey(title: String, platform: String?, shop: String?, objectId: String?) -> String {
        if let shop, let objectId, !shop.isEmpty, !objectId.isEmpty { return "\(shop):\(objectId)" }
        return "title:\(HydraTitle.normalize(title))|platform:\(platform?.lowercased() ?? "")"
    }

    private static func makeRequest(path: String, method: String = "GET", query: [URLQueryItem] = [],
                                body: Data? = nil, timeout: TimeInterval = 20) throws -> URLRequest {
        var components = URLComponents(string: base + path)!
        if !query.isEmpty { components.queryItems = query }
        guard let url = components.url else { throw HydraError.message("Invalid Hydra address.") }
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.httpMethod = method
        request.setValue("Madeira-Hydra/1.0", forHTTPHeaderField: "User-Agent")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("true", forHTTPHeaderField: "x-hydra-api")
        if let body {
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        return request
    }

    private static func data(for request: URLRequest) async throws -> Data {
        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else { throw HydraError.http(status) }
        return data
    }

    private static func encoded(_ value: String) -> String {
        value.addingPercentEncoding(withAllowedCharacters: CharacterSet.urlPathAllowed.subtracting(CharacterSet(charactersIn: "/"))) ?? value
    }

    /// Search the Hydra catalogue and return the catalogue identity + art for a
    /// title. Public endpoint; no Hydra account needed.
    static func metadata(for game: HydraGame) async throws -> HydraGameMetadata {
        var shop = game.downloads.first(where: { $0.shop != nil && $0.objectId != nil })?.shop
        var objectId = game.downloads.first(where: { $0.shop != nil && $0.objectId != nil })?.objectId
        var catalogueTitle: String?
        var genres: [String] = []
        var releaseYear: Int?
        var cover: String?
        var hero: String?

        if shop == nil || objectId == nil {
            let query = game.searchQuery
            guard !query.isEmpty else {
                return HydraGameMetadata(key: game.metadataKey, title: game.title, miss: true)
            }
            let body: [String: Any] = [
                "title": query,
                "sortBy": "popularity",
                "sortOrder": "desc",
                "tags": [],
                "publishers": [],
                "genres": [],
                "developers": [],
                "protondbSupportBadges": [],
                "deckCompatibility": [],
                "take": 8,
                "skip": 0,
            ]
            let payload = try JSONSerialization.data(withJSONObject: body)
            let request = try makeRequest(path: "/catalogue/search", method: "POST", body: payload)
            let response = try await data(for: request)
            guard let object = HydraJSON.object(response),
                  let edges = object["edges"] as? [[String: Any]], !edges.isEmpty else {
                return HydraGameMetadata(key: game.metadataKey, title: game.title, miss: true)
            }
            let wanted = game.normalizedTitle
            let chosen = edges.first(where: { HydraTitle.normalize(HydraJSON.string($0["title"]) ?? "") == wanted })
                ?? edges.first(where: { edge in
                    let candidate = HydraTitle.normalize(HydraJSON.string(edge["title"]) ?? "")
                    return !candidate.isEmpty && (candidate.hasPrefix(wanted) || wanted.hasPrefix(candidate))
                })
                ?? edges[0]
            shop = HydraJSON.string(chosen["shop"])
            objectId = HydraJSON.string(chosen["objectId"])
            catalogueTitle = HydraJSON.string(chosen["title"])
            genres = HydraJSON.strings(chosen["genres"])
            releaseYear = HydraJSON.int(chosen["releaseYear"])
            cover = HydraJSON.string(chosen["libraryImageUrl"])
        }

        guard let shop, let objectId, !shop.isEmpty, !objectId.isEmpty else {
            return HydraGameMetadata(key: game.metadataKey, title: catalogueTitle ?? game.title, miss: true)
        }

        var result = HydraGameMetadata(
            key: game.metadataKey,
            shop: shop,
            objectId: objectId,
            title: catalogueTitle ?? game.title,
            coverURL: cover,
            heroURL: hero,
            genres: genres,
            releaseYear: releaseYear
        )

        // Assets give the best box/hero art and the canonical title. A failure
        // here keeps the search result rather than throwing away the match.
        if let assetRequest = try? makeRequest(path: "/games/\(encoded(shop))/\(encoded(objectId))/assets") {
            if let assetData = try? await data(for: assetRequest), let assets = HydraJSON.object(assetData) {
                result.title = HydraJSON.string(assets["title"]) ?? result.title
                result.coverURL = HydraJSON.string(assets["coverImageUrl"])
                    ?? HydraJSON.string(assets["libraryImageUrl"])
                    ?? result.coverURL
                result.heroURL = HydraJSON.string(assets["libraryHeroImageUrl"])
                    ?? HydraJSON.string(assets["heroImageUrl"])
                    ?? result.heroURL
            }
        }
        result.fetchedAt = Date()
        result.miss = false
        return result
    }

    /// Full description for the detail sheet; fetched only when a game page opens.
    static func shopDetails(shop: String, objectId: String) async throws -> (description: String?, genres: [String]) {
        let request = try makeRequest(path: "/games/\(encoded(shop))/\(encoded(objectId))/shop-details")
        let response = try await data(for: request)
        guard let root = HydraJSON.object(response) else { return (nil, []) }
        let object = (root["data"] as? [String: Any]) ?? root
        var raw: String?
        for key in ["short_description", "about_the_game", "description", "overview", "shortDescription"] {
            if let text = HydraJSON.string(object[key]), !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                raw = text
                break
            }
        }
        var genres: [String] = []
        if let list = object["genres"] as? [Any] {
            for item in list {
                if let text = HydraJSON.string(item) { genres.append(text) }
                else if let dict = item as? [String: Any], let text = HydraJSON.string(dict["description"]) ?? HydraJSON.string(dict["name"]) {
                    genres.append(text)
                }
            }
        }
        return (raw.map(HydraHTML.plain), genres)
    }
}

enum HydraHTML {
    /// Strip tags/entities for plain SwiftUI Text. Descriptions are display-only.
    static func plain(_ raw: String) -> String {
        var out = ""
        var inTag = false
        for character in raw {
            if character == "<" { inTag = true; continue }
            if character == ">" { inTag = false; continue }
            if !inTag { out.append(character) }
        }
        out = out.replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&apos;", with: "'")
            .replacingOccurrences(of: "&nbsp;", with: " ")
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        return out.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// TorBox is checked first for a torrent/magnet. Only a cached torrent is
/// downloaded through TorBox; otherwise the caller falls back to the source's
/// direct mobile download. No uncached torrent is added to the account.
struct HydraTorBoxClient: Sendable {
    let token: String
    private static let base = "https://api.torbox.app/v1/api"
    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 25
        config.timeoutIntervalForResource = 40
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: config)
    }()

    private func makeRequest(path: String, query: [URLQueryItem] = [], method: String = "GET",
                         body: Data? = nil, contentType: String? = nil) -> URLRequest? {
        var components = URLComponents(string: Self.base + path)
        if !query.isEmpty { components?.queryItems = query }
        guard let url = components?.url else { return nil }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("Madeira-Hydra/1.0", forHTTPHeaderField: "User-Agent")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let body {
            request.httpBody = body
            if let contentType { request.setValue(contentType, forHTTPHeaderField: "Content-Type") }
        }
        return request
    }

    private func json(_ request: URLRequest) async throws -> (Int, [String: Any]) {
        let (data, response) = try await Self.session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        return (status, HydraJSON.object(data) ?? [:])
    }

    private func failure(status: Int, body: [String: Any]) -> HydraError {
        let detail = HydraJSON.string(body["detail"]) ?? HydraJSON.string(body["error"]) ?? HydraJSON.string(body["message"]) ?? ""
        if status == 401 || status == 403 { return HydraError.message("TorBox did not accept this API token. Check it in TorBox settings and try again.") }
        if status == 429 { return HydraError.message("TorBox rate limit reached. Try again shortly.") }
        if status >= 500 { return HydraError.message("TorBox is unavailable right now (HTTP \(status)).") }
        return HydraError.message(detail.isEmpty ? "TorBox answered with HTTP \(status)." : detail)
    }

    /// Validate the token with TorBox and return the account label.
    func account() async throws -> HydraTorBoxAccount {
        guard let urlRequest = makeRequest(path: "/user/me") else { throw HydraError.message("Invalid TorBox address.") }
        let (status, body) = try await json(urlRequest)
        guard (200..<300).contains(status) else { throw failure(status: status, body: body) }
        guard let data = body["data"] as? [String: Any] else {
            throw HydraError.message("TorBox did not return an account. Check the API token.")
        }
        return HydraTorBoxAccount(
            email: HydraJSON.string(data["email"]) ?? HydraJSON.string(data["username"]),
            plan: HydraJSON.string(data["plan"]) ?? HydraJSON.string(data["subscription"])
        )
    }

    /// Returns the manifest only when TorBox already has the magnet cached and
    /// ready. Returns nil when it is not cached; throws only on account/network
    /// errors (the caller still falls back to direct links).
    func cachedManifest(for magnet: String, magnetName: String?) async throws -> HydraTorBoxManifest? {
        let hash = Self.infoHash(magnet)
        // Reuse a ready torrent already in the account, without adding anything.
        if let hash {
            for page in 0..<3 {
                try Task.checkCancellation()
                let query = [
                    URLQueryItem(name: "bypass_cache", value: "true"),
                    URLQueryItem(name: "limit", value: "1000"),
                    URLQueryItem(name: "offset", value: String(page * 1000)),
                ]
                guard let listRequest = makeRequest(path: "/torrents/mylist", query: query) else { continue }
                let (status, body) = try await json(listRequest)
                if status == 401 || status == 403 { throw failure(status: status, body: body) }
                guard (200..<300).contains(status) else { continue }
                let entries = Self.list(body)
                if let existing = entries.first(where: { HydraJSON.string($0["hash"])?.lowercased() == hash }) {
                    guard Self.isReady(existing) else { return nil }
                    return try Self.manifest(existing, magnetName: magnetName)
                }
                if entries.count < 1000 { break }
            }
        }

        // Ask TorBox to add only when cached; an uncached magnet is refused and
        // nothing is added to the user's TorBox account.
        guard let url = URL(string: Self.base + "/torrents/createtorrent") else { return nil }
        let boundary = "MadeiraHydra-\(UUID().uuidString)"
        var payload = Data()
        func field(_ name: String, _ value: String) {
            payload.append(Data("--\(boundary)\r\n".utf8))
            payload.append(Data("Content-Disposition: form-data; name=\"\(name)\"\r\n\r\n".utf8))
            payload.append(Data(value.utf8))
            payload.append(Data("\r\n".utf8))
        }
        field("magnet", magnet)
        field("allow_zip", "false")
        field("add_only_if_cached", "true")
        payload.append(Data("--\(boundary)--\r\n".utf8))
        var addRequest = URLRequest(url: url)
        addRequest.httpMethod = "POST"
        addRequest.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        addRequest.setValue("Madeira-Hydra/1.0", forHTTPHeaderField: "User-Agent")
        addRequest.setValue("application/json", forHTTPHeaderField: "Accept")
        addRequest.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        addRequest.httpBody = payload
        let (addStatus, addBody) = try await json(addRequest)
        let addSuccess = HydraJSON.bool(addBody["success"]) ?? false
        if !addSuccess || addStatus >= 400 {
            let text = (HydraJSON.string(addBody["detail"]) ?? HydraJSON.string(addBody["error"]) ?? HydraJSON.string(addBody["message"]) ?? "").lowercased()
            if text.contains("not cached") || text.contains("not_cached") || text.contains("not-cached") || text.contains("uncached") || text.contains("notcached") {
                return nil
            }
            if addStatus == 401 || addStatus == 403 { throw failure(status: addStatus, body: addBody) }
            // Other failures (for example a magnet TorBox will not cache) are
            // treated as not cached so the direct link is tried.
            HydraLog.event("torbox cache check refused: \(text.isEmpty ? "status-\(addStatus)" : "not-cached")")
            return nil
        }
        let added = addBody["data"] as? [String: Any] ?? [:]
        let torrentID = HydraJSON.int(added["torrent_id"]) ?? HydraJSON.int(added["id"])
        guard let torrentID else { return nil }
        // Cached torrents are normally ready on the first check; poll briefly.
        for attempt in 0..<6 {
            try Task.checkCancellation()
            if attempt > 0 { try await Task.sleep(nanoseconds: 1_000_000_000) }
            let query = [URLQueryItem(name: "id", value: String(torrentID)), URLQueryItem(name: "bypass_cache", value: "true")]
            guard let infoRequest = makeRequest(path: "/torrents/mylist", query: query) else { return nil }
            let (status, body) = try await json(infoRequest)
            if status == 401 || status == 403 { throw failure(status: status, body: body) }
            guard (200..<300).contains(status) else { continue }
            let entries = Self.list(body)
            guard let torrent = entries.first(where: { HydraJSON.int($0["id"]) == torrentID })
                    ?? (body["data"] as? [String: Any]) else { continue }
            guard Self.isReady(torrent) else { continue }
            return try Self.manifest(torrent, magnetName: magnetName)
        }
        return nil
    }

    /// A temporary direct link for one TorBox torrent file.
    func link(torrentID: Int, fileID: Int) async throws -> URL {
        guard let urlRequest = makeRequest(path: "/torrents/requestdl", query: [
            URLQueryItem(name: "token", value: token),
            URLQueryItem(name: "torrent_id", value: String(torrentID)),
            URLQueryItem(name: "file_id", value: String(fileID)),
            URLQueryItem(name: "zip_link", value: "false"),
        ]) else { throw HydraError.message("Invalid TorBox address.") }
        let (status, body) = try await json(urlRequest)
        guard (200..<300).contains(status) else { throw failure(status: status, body: body) }
        guard HydraJSON.bool(body["success"]) == true, let raw = HydraJSON.string(body["data"]),
              let url = URL(string: raw), url.scheme == "https" || url.scheme == "http" else {
            throw HydraError.message("TorBox did not return a download link for this file. Try again shortly.")
        }
        return url
    }

    // MARK: TorBox web downloads (hosters)

    private static func formBody(_ fields: [(String, String)]) -> Data {
        var components = URLComponents()
        components.queryItems = fields.map { URLQueryItem(name: $0.0, value: $0.1) }
        return Data((components.percentEncodedQuery ?? "").utf8)
    }

    private static func webID(from payload: [String: Any]) -> Int? {
        if let id = HydraJSON.int(payload["web_id"]) ?? HydraJSON.int(payload["webdownload_id"]) ?? HydraJSON.int(payload["id"]) {
            return id
        }
        if let details = payload["details"] as? [String: Any] {
            return HydraJSON.int(details["web_id"]) ?? HydraJSON.int(details["webdownload_id"]) ?? HydraJSON.int(details["id"])
        }
        return nil
    }

    private func webItem(_ webID: Int) async throws -> [String: Any]? {
        guard let request = makeRequest(path: "/webdl/myitem", query: [
            URLQueryItem(name: "id", value: String(webID)),
            URLQueryItem(name: "bypass_cache", value: "true"),
        ]) else { return nil }
        let (status, body) = try await json(request)
        if status == 401 || status == 403 { throw failure(status: status, body: body) }
        guard (200..<300).contains(status) else { return nil }
        if let object = body["data"] as? [String: Any] { return object }
        if let list = body["data"] as? [[String: Any]] { return list.first }
        return nil
    }

    private func findWebID(link: String, name: String?) async -> Int? {
        guard let request = makeRequest(path: "/webdl/mylist", query: [
            URLQueryItem(name: "bypass_cache", value: "true"),
            URLQueryItem(name: "limit", value: "100"),
            URLQueryItem(name: "offset", value: "0"),
        ]) else { return nil }
        guard let (status, body) = try? await json(request), (200..<300).contains(status) else { return nil }
        let entries = Self.list(body)
        for item in entries {
            guard let id = HydraJSON.int(item["id"]) else { continue }
            let original = HydraJSON.string(item["original_url"]) ?? HydraJSON.string(item["url"]) ?? HydraJSON.string(item["link"])
            if original == link { return id }
            if let name, let itemName = HydraJSON.string(item["name"]), itemName == name { return id }
        }
        return entries.first.flatMap { HydraJSON.int($0["id"]) }
    }

    private static func isWebFinished(_ item: [String: Any]) -> Bool {
        let state = (HydraJSON.string(item["download_state"]) ?? HydraJSON.string(item["state"]) ?? "").lowercased()
        if state.contains("failed") || state.contains("missing") || state.contains("expired") || state.contains("error") { return false }
        let files = item["files"] as? [[String: Any]] ?? []
        guard !files.isEmpty else { return false }
        let finished = HydraJSON.bool(item["download_finished"]) ?? false
        let present = HydraJSON.bool(item["download_present"]) ?? true
        if finished && present { return true }
        return state == "completed" || state == "cached"
    }

    private static func webManifest(from item: [String: Any], fallbackName: String) throws -> HydraTorBoxManifest {
        let webID = HydraJSON.int(item["id"]) ?? HydraJSON.int(item["web_id"]) ?? HydraJSON.int(item["webdownload_id"])
        let rawFiles = item["files"] as? [[String: Any]] ?? []
        guard let webID, webID >= 0, !rawFiles.isEmpty else {
            throw HydraError.message("TorBox did not provide downloadable files for this web download.")
        }
        var files: [HydraTorBoxFile] = []
        var seenIDs = Set<Int>()
        var seenPaths = Set<String>()
        var total: Int64 = 0
        for (index, raw) in rawFiles.enumerated() {
            guard let fileID = HydraJSON.int(raw["id"]), fileID >= 0, seenIDs.insert(fileID).inserted else {
                throw HydraError.message("TorBox returned an invalid file list.")
            }
            let rawName = HydraJSON.string(raw["name"]) ?? HydraJSON.string(raw["short_name"]) ?? "file-\(index + 1)"
            var relative = HydraFiles.safeRelativePath(rawName) ?? HydraFiles.safeName(rawName, fallback: "file-\(index + 1)")
            if relative.isEmpty { relative = "file-\(index + 1)" }
            var unique = relative
            var n = 2
            while seenPaths.contains(unique.lowercased()) {
                let ext = (relative as NSString).pathExtension
                let stem = (relative as NSString).deletingPathExtension
                unique = stem + "-\(n)" + (ext.isEmpty ? "" : "." + ext)
                n += 1
            }
            seenPaths.insert(unique.lowercased())
            let size = max(0, HydraJSON.int64(raw["size"]) ?? 0)
            total += size
            files.append(HydraTorBoxFile(id: fileID, path: unique, size: size))
        }
        if total == 0 { total = max(0, HydraJSON.int64(item["size"]) ?? 0) }
        let name = HydraJSON.string(item["name"]) ?? fallbackName
        return HydraTorBoxManifest(
            torrentID: webID,
            name: name,
            files: files,
            totalSize: total,
            archiveOnly: files.count == 1 && rawFiles.first.flatMap { HydraJSON.bool($0["zipped"]) } == true
        )
    }

    /// MD5 of a link, as TorBox uses for Web Download cache checks.
    static func webHash(_ link: String) -> String {
        Insecure.MD5.hash(data: Data(link.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// True when TorBox already has this hoster link cached. TorBox caches
    /// checkcached results for about an hour.
    func webCached(link: String) async throws -> Bool {
        let hash = Self.webHash(link)
        guard let request = makeRequest(path: "/webdl/checkcached", query: [
            URLQueryItem(name: "hash", value: hash),
            URLQueryItem(name: "format", value: "object"),
        ]) else { throw HydraError.message("Invalid TorBox address.") }
        let (status, body) = try await json(request)
        guard (200..<300).contains(status) else { throw failure(status: status, body: body) }
        guard HydraJSON.bool(body["success"]) != false else { return false }
        if let data = body["data"] as? [String: Any], let value = data[hash] {
            if value is NSNull { return false }
            if let flag = value as? Bool { return flag }
            return true
        }
        if let list = body["data"] as? [[String: Any]] {
            return list.contains { item in
                let itemHash = (HydraJSON.string(item["hash"]) ?? "").lowercased()
                return itemHash == hash
            }
        }
        if let hashes = body["data"] as? [String] {
            return hashes.contains { $0.lowercased() == hash }
        }
        return false
    }

    /// Adds a hoster page link to TorBox Web Downloads and waits until TorBox
    /// has fetched the file(s) into its cloud. Checks the TorBox cache first;
    /// when cached, the existing web download is loaded instead of fetching
    /// the hoster again.
    func webManifest(link: String, name: String?, password: String?,
                     onStatus: @escaping (String) -> Void = { _ in }) async throws -> HydraTorBoxManifest {
        onStatus("Checking TorBox cache…")
        var cached = false
        do {
            cached = try await webCached(link: link)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            if Task.isCancelled || (error as? URLError)?.code == .cancelled { throw CancellationError() }
            HydraLog.event("torbox web cache check unavailable")
        }
        if cached {
            onStatus("TorBox cache hit · loading files…")
        } else {
            onStatus("TorBox fetching hoster…")
        }
        var fields: [(String, String)] = [("link", link), ("details", "true")]
        if cached { fields.append(("add_only_if_cached", "true")) }
        if let name, !name.isEmpty { fields.append(("name", name)) }
        if let password, !password.isEmpty { fields.append(("password", password)) }
        guard let request = makeRequest(path: "/webdl/createwebdownload", method: "POST",
                                       body: Self.formBody(fields),
                                       contentType: "application/x-www-form-urlencoded") else {
            throw HydraError.message("Invalid TorBox address.")
        }
        let (status, body) = try await json(request)
        if status >= 400 || HydraJSON.bool(body["success"]) == false {
            let detail = (HydraJSON.string(body["detail"]) ?? HydraJSON.string(body["error"]) ?? HydraJSON.string(body["message"]) ?? "").lowercased()
            if detail.contains("unsupported") || detail.contains("unsupported_site") {
                throw HydraError.message("TorBox does not support this hosting site. Choose another version or source.")
            }
            if cached, detail.contains("cached") {
                // Cache entry expired between checkcached and create: retry a normal fetch.
                return try await webManifestFresh(link: link, name: name, password: password, onStatus: onStatus)
            }
            throw failure(status: status, body: body)
        }
        let data = body["data"] as? [String: Any] ?? [:]
        if cached, let details = data["details"] as? [String: Any], Self.isWebFinished(details) {
            if let ready = try? Self.webManifest(from: details, fallbackName: name ?? "TorBox Web Download") {
                return ready
            }
        }
        var webID = Self.webID(from: data)
        if webID == nil { webID = await findWebID(link: link, name: name) }
        guard let webID else {
            throw HydraError.message("TorBox did not return a web download ID.")
        }
        return try await waitForWebManifest(webID: webID, name: name ?? "TorBox Web Download", onStatus: onStatus)
    }

    private func webManifestFresh(link: String, name: String?, password: String?,
                                   onStatus: @escaping (String) -> Void) async throws -> HydraTorBoxManifest {
        var fields: [(String, String)] = [("link", link), ("details", "true")]
        if let name, !name.isEmpty { fields.append(("name", name)) }
        if let password, !password.isEmpty { fields.append(("password", password)) }
        guard let request = makeRequest(path: "/webdl/createwebdownload", method: "POST",
                                       body: Self.formBody(fields),
                                       contentType: "application/x-www-form-urlencoded") else {
            throw HydraError.message("Invalid TorBox address.")
        }
        let (status, body) = try await json(request)
        if status >= 400 || HydraJSON.bool(body["success"]) == false {
            let detail = (HydraJSON.string(body["detail"]) ?? HydraJSON.string(body["error"]) ?? HydraJSON.string(body["message"]) ?? "").lowercased()
            if detail.contains("unsupported") || detail.contains("unsupported_site") {
                throw HydraError.message("TorBox does not support this hosting site. Choose another version or source.")
            }
            throw failure(status: status, body: body)
        }
        let data = body["data"] as? [String: Any] ?? [:]
        var webID = Self.webID(from: data)
        if webID == nil { webID = await findWebID(link: link, name: name) }
        guard let webID else {
            throw HydraError.message("TorBox did not return a web download ID.")
        }
        return try await waitForWebManifest(webID: webID, name: name ?? "TorBox Web Download", onStatus: onStatus)
    }

    private func waitForWebManifest(webID: Int, name: String,
                                     onStatus: @escaping (String) -> Void) async throws -> HydraTorBoxManifest {
        for attempt in 0..<600 {
            try Task.checkCancellation()
            if attempt > 0 { try await Task.sleep(nanoseconds: 3_000_000_000) }
            guard let item = try await webItem(webID) else { continue }
            let state = (HydraJSON.string(item["download_state"]) ?? HydraJSON.string(item["state"]) ?? "processing").lowercased()
            if state.contains("failed") || state.contains("missing") || state.contains("expired") || state.contains("error") {
                let detail = HydraJSON.string(item["error"]) ?? HydraJSON.string(item["detail"]) ?? state
                throw HydraError.message("TorBox could not fetch this hoster link: \(detail)")
            }
            let progress = HydraJSON.double(item["progress"]) ?? 0
            let pct = progress > 1 ? progress : progress * 100
            let percentText = pct > 0 ? String(format: "%.0f%%", pct) : ""
            let cached = HydraJSON.bool(item["cached"]) == true || state == "cached"
            let prefix = cached ? "TorBox cache hit · loading…" : "TorBox fetching hoster…"
            onStatus("\(prefix) \(state) \(percentText)".trimmingCharacters(in: .whitespaces))
            if Self.isWebFinished(item) {
                return try Self.webManifest(from: item, fallbackName: name)
            }
        }
        throw HydraError.message("TorBox took too long to fetch this hoster link. Try again later.")
    }

    /// Temporary direct link for one TorBox web download file.
    func webLink(webID: Int, fileID: Int) async throws -> URL {
        guard let urlRequest = makeRequest(path: "/webdl/requestdl", query: [
            URLQueryItem(name: "token", value: token),
            URLQueryItem(name: "web_id", value: String(webID)),
            URLQueryItem(name: "file_id", value: String(fileID)),
            URLQueryItem(name: "zip_link", value: "false"),
        ]) else { throw HydraError.message("Invalid TorBox address.") }
        let (status, body) = try await json(urlRequest)
        guard (200..<300).contains(status) else { throw failure(status: status, body: body) }
        guard HydraJSON.bool(body["success"]) == true, let raw = HydraJSON.string(body["data"]),
              let url = URL(string: raw), url.scheme == "https" || url.scheme == "http" else {
            throw HydraError.message("TorBox did not return a download link for this web file. Try again shortly.")
        }
        return url
    }

    private static func list(_ body: [String: Any]) -> [[String: Any]] {
        if let array = body["data"] as? [[String: Any]] { return array }
        if let one = body["data"] as? [String: Any] { return [one] }
        return []
    }

    private static func isReady(_ torrent: [String: Any]) -> Bool {
        HydraJSON.bool(torrent["download_finished"]) == true && HydraJSON.bool(torrent["download_present"]) == true
    }

    private static func manifest(_ torrent: [String: Any], magnetName: String?) throws -> HydraTorBoxManifest {
        let torrentID = HydraJSON.int(torrent["id"])
        let rawFiles = torrent["files"] as? [[String: Any]] ?? []
        guard let torrentID, torrentID >= 0, !rawFiles.isEmpty else {
            throw HydraError.message("TorBox did not provide downloadable files for this torrent.")
        }
        let rawPaths = rawFiles.map { raw -> String in
            HydraJSON.string(raw["name"]).flatMap { $0.isEmpty ? nil : $0 }
                ?? HydraJSON.string(raw["short_name"])
                ?? ""
        }
        let segments: [[String]] = rawPaths.map { raw in
            raw.replacingOccurrences(of: "\\", with: "/").split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        }
        let sharedRoot: String? = {
            guard let first = segments.first?.first, !first.isEmpty else { return nil }
            let root = HydraFiles.safeName(first, fallback: "")
            guard !root.isEmpty else { return nil }
            let all = segments.allSatisfy { parts in
                parts.count > 1 && HydraFiles.safeName(parts[0], fallback: "").lowercased() == root.lowercased()
            }
            return all ? first : nil
        }()
        let providerName = sharedRoot ?? HydraJSON.string(torrent["name"]) ?? ""
        let chosenName: String = {
            let stripped = providerName.lowercased().hasSuffix(".zip") ? String(providerName.dropLast(4)) : providerName
            let opaque = (32...64).contains(stripped.count) && stripped.allSatisfy { $0.isHexDigit }
            if opaque, let magnetName, !magnetName.isEmpty { return magnetName }
            return providerName.isEmpty ? "TorBox game" : providerName
        }()
        let rootName = HydraFiles.safeName(chosenName, fallback: "TorBox game")
        var files: [HydraTorBoxFile] = []
        var seenIDs = Set<Int>()
        var seenPaths = Set<String>()
        var total: Int64 = 0
        for (index, raw) in rawFiles.enumerated() {
            guard let fileID = HydraJSON.int(raw["id"]), fileID >= 0, seenIDs.insert(fileID).inserted else {
                throw HydraError.message("TorBox returned an invalid file list.")
            }
            let rawPath = rawPaths[index]
            guard !rawPath.isEmpty, !rawPath.hasPrefix("/"), !rawPath.hasPrefix("\\") else {
                throw HydraError.message("TorBox returned an unsafe file path.")
            }
            var parts = segments[index]
            if let sharedRoot, let first = parts.first,
               HydraFiles.safeName(first, fallback: "").lowercased() == HydraFiles.safeName(sharedRoot, fallback: "").lowercased() {
                parts.removeFirst()
            }
            let safeParts = parts.map { HydraFiles.safeName($0, fallback: "file") }
            guard !safeParts.isEmpty, !safeParts.contains(where: { $0 == "." || $0 == ".." }) else {
                throw HydraError.message("TorBox returned an unsafe file path.")
            }
            let relative = rootName + "/" + safeParts.joined(separator: "/")
            guard seenPaths.insert(relative.lowercased()).inserted else {
                throw HydraError.message("TorBox returned files with the same path.")
            }
            let size = max(0, HydraJSON.int64(raw["size"]) ?? 0)
            total += size
            files.append(HydraTorBoxFile(id: fileID, path: relative, size: size))
        }
        return HydraTorBoxManifest(
            torrentID: torrentID,
            name: rootName,
            files: files,
            totalSize: total,
            archiveOnly: files.count == 1 && HydraJSON.bool(rawFiles[0]["zipped"]) == true
        )
    }

    /// First v1 info hash in a magnet URI, lowercased hex. Base32 hashes are
    /// ignored (the cache check still runs via createtorrent).
    static func infoHash(_ magnet: String) -> String? {
        guard let query = magnet.split(separator: "?", maxSplits: 1).dropFirst().first else { return nil }
        for pair in query.split(separator: "&") {
            let parts = pair.split(separator: "=", maxSplits: 1)
            guard parts.count == 2, parts[0].lowercased() == "xt" else { continue }
            let value = String(parts[1])
            guard let hash = value.range(of: "urn:btih:", options: .caseInsensitive).map({ String(value[$0.upperBound...]) }) else { continue }
            let lower = hash.lowercased()
            if lower.count == 40, lower.allSatisfy({ $0.isHexDigit }) { return lower }
        }
        return nil
    }

    static func magnetName(_ magnet: String) -> String? {
        guard let query = magnet.split(separator: "?", maxSplits: 1).dropFirst().first else { return nil }
        for pair in query.split(separator: "&") {
            let parts = pair.split(separator: "=", maxSplits: 1)
            guard parts.count == 2, parts[0].lowercased() == "dn" else { continue }
            return String(parts[1]).removingPercentEncoding ?? String(parts[1])
        }
        return nil
    }
}
