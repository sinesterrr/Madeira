// SPDX-License-Identifier: GPL-3.0-or-later
// Fork-only Hydra store: download queue, TorBox cache-first resolution, direct
// multi-worker downloads, archive extraction and final game-folder placement.
// Everything downloaded is temporary: archives are deleted as soon as the
// game folder is staged, and cancelled/failed/abandoned files are swept.

import Foundation
import Combine

/// Background staging helpers (off the main actor).
enum HydraDownloadStaging {
    private static func isRegularFile(_ url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
    }

    private static func isDirectory(_ url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
    }

    private static func looksLikeHTML(_ url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        let head = (try? handle.read(upToCount: 512)) ?? Data()
        let text = String(decoding: head, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        return text.hasPrefix("<!doctype html") || text.hasPrefix("<html")
    }

    /// Human label for the archive being unpacked, e.g. ZIP, RAR, 7z.
    static func archiveLabel(in temp: URL) -> String {
        let fm = FileManager.default
        let top = (try? fm.contentsOfDirectory(at: temp, includingPropertiesForKeys: [.isDirectoryKey], options: [])) ?? []
        let entries: [URL] = {
            if top.count == 1, let only = top.first, isDirectory(only) {
                return (try? fm.contentsOfDirectory(at: only, includingPropertiesForKeys: [.isDirectoryKey], options: [])) ?? top
            }
            return top
        }()
        for url in entries {
            let name = url.lastPathComponent.lowercased()
            if name.hasSuffix(".rar") || name.hasSuffix(".r00") || name.contains(".part") && name.hasSuffix(".rar") { return "RAR" }
            if name.hasSuffix(".zip") || name.hasSuffix(".z01") { return "ZIP" }
            if name.hasSuffix(".7z") || name.hasSuffix(".7z.001") { return "7z" }
            if name.hasSuffix(".tar") || name.contains(".tar.") || name.hasSuffix(".tgz") { return "TAR" }
            if name.hasSuffix(".iso") { return "ISO" }
            if name.hasSuffix(".gz") || name.hasSuffix(".bz2") || name.hasSuffix(".xz") { return "archive" }
        }
        return ""
    }

    private static func companionDoc(_ url: URL) -> Bool {
        let ext = url.pathExtension.lowercased()
        return ["nfo", "txt", "sfv", "diz", "url", "jpg", "jpeg", "png"].contains(ext)
    }

    private static func splitBase(_ name: String) -> String {
        let lower = name.lowercased()
        // x.part01.rar / x.part1.rar
        if let range = lower.range(of: ".part", options: .backwards) {
            let tail = lower[range.upperBound...].split(separator: ".", maxSplits: 1).first.map(String.init) ?? ""
            if Int(tail) != nil { return String(lower[..<range.lowerBound]) }
        }
        let parts = lower.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        // x.7z.001 / x.zip.001
        if let last = parts.last, last.count == 3, Int(last) != nil {
            return parts.dropLast().joined(separator: ".")
        }
        // x.r00 / x.r01 (RAR volumes next to x.rar): group with x.rar
        if let last = parts.last, last.count == 3, last.hasPrefix("r"), Int(last.dropFirst()) != nil {
            return parts.dropLast().joined(separator: ".")
        }
        // x.z01 / x.z02 (split ZIP volumes next to x.zip)
        if let last = parts.last, last.count == 3, last.hasPrefix("z"), Int(last.dropFirst()) != nil {
            return parts.dropLast().joined(separator: ".") + ".zip"
        }
        // A single .rar is the first volume of x.rar + x.r00 + ...
        if parts.last == "rar" && parts.count > 1 {
            return parts.dropLast().joined(separator: ".")
        }
        return lower
    }

    private static func move(_ source: URL, to target: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        if fm.fileExists(atPath: target.path) { try fm.removeItem(at: target) }
        try fm.moveItem(at: source, to: target)
    }

    private static func merge(_ source: URL, into destination: URL) throws {
        let fm = FileManager.default
        let items = try fm.contentsOfDirectory(at: source, includingPropertiesForKeys: [.isDirectoryKey], options: [])
        for item in items {
            let target = destination.appendingPathComponent(item.lastPathComponent)
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: target.path, isDirectory: &isDir), isDir.boolValue, isDirectory(item) {
                try merge(item, into: target)
            } else {
                try move(item, to: target)
            }
        }
    }

    /// Turns the files in `temp` into `staging`:
    /// - one archive or one split archive group is unpacked into staging;
    /// - loose files/folders are moved into staging as they are;
    /// - the shared top-level folder of a torrent is removed;
    /// - archives are deleted once unpacked (the whole temp dir is deleted by
    ///   the caller after this returns).
    @discardableResult
    static func prepare(temp: URL, staging: URL, password: String?,
                        progress: @escaping (UInt64, UInt64) -> Void = { _, _ in }) throws -> Bool {
        let fm = FileManager.default
        try? fm.removeItem(at: staging)
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        let top = try fm.contentsOfDirectory(at: temp, includingPropertiesForKeys: [.isDirectoryKey, .isRegularFileKey], options: [])
        let contentRoot: URL = {
            if top.count == 1, let only = top.first, isDirectory(only) { return only }
            return temp
        }()
        let entries = try fm.contentsOfDirectory(at: contentRoot, includingPropertiesForKeys: [.isDirectoryKey, .isRegularFileKey], options: [])
        guard !entries.isEmpty else { throw HydraError.archiveDamaged("download is empty") }
        if entries.count == 1, let only = entries.first, isRegularFile(only), looksLikeHTML(only) {
            throw HydraError.message("This link returned a web page instead of a file. Use a TorBox-supported hoster, FileKeeper or MegaDB link, or choose another version.")
        }
        let directories = entries.filter { isDirectory($0) }
        let files = entries.filter { isRegularFile($0) }
        let candidates = files.filter { HydraFiles.looksLikeArchive($0) }
        let companionsOnly = files.allSatisfy { HydraFiles.looksLikeArchive($0) || companionDoc($0) }
        let groups = Dictionary(grouping: candidates, by: { splitBase($0.lastPathComponent) })

        if !candidates.isEmpty, directories.isEmpty, companionsOnly {
            // One split/archive group, or several independent archives: unpack
            // each group, merging into staging, then the temp archives go.
            let orderedGroups = groups.values.sorted { lhs, rhs in
                (lhs.first?.lastPathComponent ?? "").localizedStandardCompare(rhs.first?.lastPathComponent ?? "") == .orderedAscending
            }
            for group in orderedGroups {
                try Task.checkCancellation()
                if orderedGroups.count == 1 {
                    try HydraArchive.extract(archives: group, to: staging, password: password, progress: progress)
                } else {
                    let part = temp.appendingPathComponent(".hydra-part-\(UUID().uuidString)", isDirectory: true)
                    try? fm.removeItem(at: part)
                    do {
                        try HydraArchive.extract(archives: group, to: part, password: password, progress: progress)
                        try merge(part, into: staging)
                        try? fm.removeItem(at: part)
                    } catch {
                        try? fm.removeItem(at: part)
                        throw error
                    }
                }
            }
            return true
        }

        // Loose files/folders (a portable game, a folder of files, or an
        // installer repack): move them into staging as they are.
        for entry in entries {
            try Task.checkCancellation()
            try move(entry, to: staging.appendingPathComponent(entry.lastPathComponent))
        }
        return false
    }

    /// Removes one common top-level folder, so the game's files sit directly
    /// in its Hydra folder.
    static func flattenSingleFolder(_ staging: URL) throws {
        let fm = FileManager.default
        let entries = try fm.contentsOfDirectory(at: staging, includingPropertiesForKeys: [.isDirectoryKey], options: [])
        guard entries.count == 1, let only = entries.first, isDirectory(only) else { return }
        let aside = staging.deletingLastPathComponent().appendingPathComponent(".hydra-flatten-\(UUID().uuidString)", isDirectory: true)
        try? fm.removeItem(at: aside)
        try fm.moveItem(at: only, to: aside)
        try? fm.removeItem(at: staging)
        try fm.moveItem(at: aside, to: staging)
    }
}

private enum HydraResolvedPlan {
    case torBox(HydraTorBoxManifest)
    case direct(attempts: [[String]])
}

// MARK: file hoster resolution

private final class HydraRedirectCapture: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private(set) var location: URL?

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        location = request.url
        completionHandler(nil)
    }
}

enum HydraHosterResolver {
    enum Kind {
        case torBox
        case fileKeeper
        case megaDB
        case unsupported(String)
    }

    static let browserUA = "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1"
    private static let torBoxDomains = [
        "datanodes.to", "vikingfile.com", "vik1ngfile.site", "vikingf1le.us.to",
        "gofile.io", "1fichier.com", "bzzhr.to", "bzzhr.co", "buzzheavier.com",
        "pixeldrain.com", "pixeldrain.dev",
    ]

    static func kind(for url: URL) -> Kind? {
        guard let rawHost = url.host?.lowercased() else { return nil }
        let host = rawHost.hasPrefix("www.") ? String(rawHost.dropFirst(4)) : rawHost
        func matches(_ domain: String) -> Bool { host == domain || host.hasSuffix("." + domain) }
        if torBoxDomains.contains(where: matches) { return .torBox }
        if matches("filekeeper.net") { return .fileKeeper }
        if matches("megadb.net") || matches("megadb.xyz") { return .megaDB }
        if matches("fileditchfiles.st") || matches("fileditch.com") { return .unsupported("FileDitch") }
        return nil
    }

    static func isHoster(_ raw: String) -> Bool {
        URL(string: raw).map { kind(for: $0) != nil } ?? false
    }

    static func displayName(for url: URL) -> String {
        guard let rawHost = url.host?.lowercased() else { return "Hoster" }
        let host = rawHost.hasPrefix("www.") ? String(rawHost.dropFirst(4)) : rawHost
        func matches(_ domain: String) -> Bool { host == domain || host.hasSuffix("." + domain) }
        if matches("datanodes.to") { return "DataNodes" }
        if matches("vikingfile.com") || matches("vik1ngfile.site") || matches("vikingf1le.us.to") { return "VikingFile" }
        if matches("gofile.io") { return "GoFile" }
        if matches("1fichier.com") { return "1Fichier" }
        if matches("bzzhr.to") || matches("bzzhr.co") || matches("buzzheavier.com") { return "Buzzheavier" }
        if matches("pixeldrain.com") || matches("pixeldrain.dev") { return "PixelDrain" }
        if matches("filekeeper.net") { return "FileKeeper" }
        if matches("megadb.net") || matches("megadb.xyz") { return "MegaDB" }
        if matches("fileditchfiles.st") || matches("fileditch.com") { return "FileDitch" }
        return host
    }

    static func linkKind(for raw: String) -> HydraDownloadLinkKind {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.lowercased().hasPrefix("magnet:") { return .torrent }
        guard let url = URL(string: value), let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            return .link
        }
        if let hosterKind = kind(for: url) {
            switch hosterKind {
            case .unsupported(let name): return .hoster(name)
            default: return .hoster(displayName(for: url))
            }
        }
        if url.pathExtension.lowercased() == "torrent" { return .torrentFile }
        return .directFile
    }

    static func linkRoute(for raw: String) -> HydraDownloadRoute {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.lowercased().hasPrefix("magnet:") { return .torBoxTorrent }
        guard let url = URL(string: value), let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            return .unsupported
        }
        if let hosterKind = kind(for: url) {
            switch hosterKind {
            case .torBox: return .torBoxWeb
            case .fileKeeper, .megaDB: return .directPhone
            case .unsupported: return .unsupported
            }
        }
        if url.pathExtension.lowercased() == "torrent" { return .unsupported }
        return .directPhone
    }

    static func addressLabel(for raw: String) -> String {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.lowercased().hasPrefix("magnet:") {
            if let range = value.range(of: "urn:btih:", options: .caseInsensitive) {
                let hash = value[range.upperBound...].prefix(12)
                return "magnet:?xt=urn:btih:\(hash)…"
            }
            return String(value.prefix(48))
        }
        if let url = URL(string: value), let host = url.host {
            let last = url.lastPathComponent
            if last.isEmpty || last == "/" { return host }
            return host + "/" + String(last.prefix(28))
        }
        return String(value.prefix(56))
    }

    static func resolveLocal(url: URL, onStatus: @escaping (String) -> Void) async throws -> URL {
        switch kind(for: url) {
        case .fileKeeper:
            return try await resolveFileKeeper(url: url, onStatus: onStatus)
        case .megaDB:
            return try await resolveMegaDB(url: url, onStatus: onStatus)
        default:
            return url
        }
    }

    private static func decodeEntities(_ value: String) -> String {
        var out = value
        for (key, replacement) in [("&amp;", "&"), ("&quot;", "\""), ("&#039;", "'"), ("&#39;", "'"), ("&lt;", "<"), ("&gt;", ">")] {
            out = out.replacingOccurrences(of: key, with: replacement)
        }
        return out
    }

    private static func firstGroup(_ pattern: String, in text: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return nil }
        let ns = text as NSString
        guard let match = regex.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)), match.numberOfRanges > 1 else { return nil }
        return decodeEntities(ns.substring(with: match.range(at: 1)))
    }

    private static func attribute(_ name: String, in html: String) -> String? {
        for pattern in ["data-\(name)\\s*=\\s*\"([^\"]*)\"", "data-\(name)\\s*=\\s*'([^']*)'"] {
            if let value = firstGroup(pattern, in: html) { return value }
        }
        return nil
    }

    private static func browserRequest(_ url: URL, referer: String? = nil) -> URLRequest {
        var request = URLRequest(url: url, timeoutInterval: 30)
        request.setValue(browserUA, forHTTPHeaderField: "User-Agent")
        if let referer { request.setValue(referer, forHTTPHeaderField: "Referer") }
        return request
    }

    private static func resolveFileKeeper(url: URL, onStatus: @escaping (String) -> Void) async throws -> URL {
        onStatus("Resolving FileKeeper link…")
        let (data, response) = try await URLSession.shared.data(for: browserRequest(url, referer: "https://filekeeper.net/"))
        guard let http = response as? HTTPURLResponse else { throw HydraError.message("FileKeeper did not answer.") }
        guard (200..<300).contains(http.statusCode) else { throw HydraError.message("FileKeeper returned HTTP \(http.statusCode).") }
        let finalURL = http.url ?? url
        let html = String(decoding: data, as: UTF8.self)
        guard let code = attribute("code", in: html), !code.isEmpty else {
            throw HydraError.message("Could not read the FileKeeper page.")
        }
        if attribute("has-password", in: html)?.lowercased() == "true" {
            throw HydraError.message("FileKeeper file is password protected.")
        }
        if attribute("has-captcha", in: html)?.lowercased() == "true" {
            throw HydraError.message("FileKeeper requires a captcha for this file.")
        }
        let countdown = Int(attribute("countdown", in: html) ?? "") ?? 0
        if countdown > 0 {
            onStatus("Waiting FileKeeper countdown…")
            try await Task.sleep(nanoseconds: UInt64(min(countdown, 30)) * 1_000_000_000)
        }
        let method = attribute("method", in: html).flatMap { $0.isEmpty ? nil : $0 } ?? "Free download"
        let fields: [(String, String)] = [
            ("op", "download2"),
            ("id", code),
            ("rand", attribute("rand", in: html) ?? ""),
            ("dl_token", attribute("dl-token", in: html) ?? ""),
            ("referer", attribute("referer", in: html) ?? ""),
            ("method_free", method),
            ("down_direct", "1"),
        ]
        var components = URLComponents()
        components.queryItems = fields.map { URLQueryItem(name: $0.0, value: $0.1) }
        var post = URLRequest(url: finalURL, timeoutInterval: 30)
        post.httpMethod = "POST"
        post.httpBody = Data((components.percentEncodedQuery ?? "").utf8)
        post.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        post.setValue(browserUA, forHTTPHeaderField: "User-Agent")
        post.setValue(finalURL.absoluteString, forHTTPHeaderField: "Referer")
        let capture = HydraRedirectCapture()
        let (_, postResponse) = try await URLSession.shared.data(for: post, delegate: capture)
        if let location = capture.location { return location }
        if let http = postResponse as? HTTPURLResponse,
           let raw = http.value(forHTTPHeaderField: "Location"),
           let next = URL(string: raw, relativeTo: finalURL)?.absoluteURL {
            return next
        }
        throw HydraError.message("FileKeeper did not return a download link.")
    }

    private static func resolveMegaDB(url: URL, onStatus: @escaping (String) -> Void) async throws -> URL {
        onStatus("Resolving MegaDB link…")
        let (data, response) = try await URLSession.shared.data(for: browserRequest(url, referer: "https://megadb.net/"))
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw HydraError.message("MegaDB did not return a download page.")
        }
        let html = String(decoding: data, as: UTF8.self)
        guard let finalURLString = firstGroup("finalDownloadUrl\\s*=\\s*['\"]([^'\"]+)['\"]", in: html),
              let finalURL = URL(string: finalURLString) else {
            throw HydraError.message("Could not read the MegaDB page.")
        }
        let seconds = Int(firstGroup("var\\s+seconds\\s*=\\s*(\\d+)", in: html) ?? "") ?? 10
        if seconds > 0 {
            onStatus("Waiting MegaDB countdown…")
            let delay = UInt64(min(seconds, 30)) * 1_000_000_000 + 300_000_000
            try await Task.sleep(nanoseconds: delay)
        }
        var head = browserRequest(finalURL, referer: url.absoluteString)
        head.httpMethod = "HEAD"
        let capture = HydraRedirectCapture()
        let (_, headResponse) = try await URLSession.shared.data(for: head, delegate: capture)
        if let location = capture.location { return location }
        if let http = headResponse as? HTTPURLResponse {
            if let raw = http.value(forHTTPHeaderField: "Location"), let next = URL(string: raw, relativeTo: finalURL)?.absoluteURL {
                return next
            }
            let type = (http.value(forHTTPHeaderField: "Content-Type") ?? "").lowercased()
            if (200..<300).contains(http.statusCode), !type.contains("text/html") { return finalURL }
        }
        throw HydraError.message("MegaDB did not return a download link.")
    }
}

@MainActor
final class HydraDownloadCenter: ObservableObject {
    static let shared = HydraDownloadCenter()

    @Published private(set) var jobs: [HydraDownloadJob] = []
    private let background = SteamDownloadBackground(source: "Hydra", suffix: "hydra")
    private var queue: [UUID] = []
    private var activeID: UUID?
    private var activeTask: Task<Void, Never>?
    private var backgroundPaused = false
    private var backgroundProgress: Int64 = 0

    private init() {
        background.attach(
            active: { [weak self] in
                guard let self else { return false }
                return self.jobs.contains { job in
                    job.state == .queued || job.state == .checking || job.state == .downloading || job.state == .extracting
                }
            },
            pause: { [weak self] in self?.pauseForBackground() },
            resume: { [weak self] in self?.resumeAfterBackground() }
        )
    }

    func job(for gameID: String) -> HydraDownloadJob? {
        jobs.first(where: { $0.gameID == gameID && $0.state != .failed })
            ?? jobs.first(where: { $0.gameID == gameID })
    }

    func enqueue(gameID: String, title: String, download: HydraFeedDownload, link: HydraDownloadLink? = nil) {
        let store = HydraStore.shared
        if jobs.contains(where: { $0.gameID == gameID && $0.state != .failed }) { return }
        if store.isInstalled(gameID) { return }
        let chosenLink = link ?? download.links.first(where: { $0.route.isSupported }) ?? download.links.first
        let selectedDownload = chosenLink.map { download.narrowed(to: $0) } ?? download
        var job = HydraDownloadJob(gameID: gameID, title: title, sourceName: download.sourceName, download: selectedDownload)
        job.link = chosenLink
        job.state = .queued
        jobs.append(job)
        queue.append(job.id)
        HydraLog.event("queued: \(download.sourceName) link=\(chosenLink?.kind.label ?? "version")")
        pump()
    }

    /// Manually download any pasted link. Direct links, supported hosters and
    /// cached magnets use the same TorBox/direct pipeline as feed entries.
    /// Non-archive files stay directly in drive_c/Hydra; archives are unpacked
    /// into a named folder and the archive file is deleted.
    @discardableResult
    func enqueueDirectLink(_ raw: String) throws -> UUID {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { throw HydraError.message("Paste a download link first.") }
        let lower = value.lowercased()
        var title = "Download"
        if lower.hasPrefix("magnet:") {
            guard value.count > 8 else { throw HydraError.message("That magnet link is not valid.") }
            let name = HydraTorBoxClient.magnetName(value) ?? "Torrent download"
            let stem = (name as NSString).deletingPathExtension
            title = HydraFiles.safeName(stem.isEmpty ? name : stem, fallback: "Torrent download")
        } else {
            guard let url = URL(string: value),
                  let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
                  url.host != nil else {
                throw HydraError.message("Enter a full http(s) link or a magnet link.")
            }
            let name = HydraFiles.filename(from: url, fallback: "Download")
            let stem = (name as NSString).deletingPathExtension
            title = HydraFiles.safeName(stem.isEmpty ? name : stem, fallback: "Download")
        }
        let sourceID = UUID()
        let download = HydraFeedDownload(
            sourceID: sourceID,
            sourceName: "Direct link",
            index: 0,
            title: title,
            uris: [value],
            uriGroups: [],
            uploadDate: "",
            fileSize: "",
            platform: nil,
            tags: [],
            filePassword: nil,
            defaultCommandArgs: nil,
            shop: nil,
            objectId: nil
        )
        let link = download.links.first
        if let link, !link.route.isSupported {
            throw HydraError.message("\(link.kind.label) links aren't supported. Use a direct file link, a TorBox-supported hoster, FileKeeper or MegaDB.")
        }
        let selectedDownload = link.map { download.narrowed(to: $0) } ?? download
        let gameID = "direct-" + UUID().uuidString
        var job = HydraDownloadJob(gameID: gameID, title: title, sourceName: "Direct link", download: selectedDownload)
        job.link = link
        job.isDirectLink = true
        job.state = .queued
        jobs.append(job)
        queue.append(job.id)
        HydraLog.event("queued direct link")
        pump()
        return job.id
    }

    func pause(_ id: UUID) {
        pause(id, automatic: false)
    }

    private func pause(_ id: UUID, automatic: Bool) {
        guard let index = jobs.firstIndex(where: { $0.id == id }) else { return }
        let current = jobs[index]
        guard current.state == .queued || current.state == .checking || current.state == .downloading || current.state == .extracting else { return }
        if current.state == .queued {
            queue.removeAll(where: { $0 == id })
            jobs[index].state = .paused
            jobs[index].pausedByBackground = automatic
            jobs[index].message = "Paused"
            return
        }
        jobs[index].state = .paused
        jobs[index].pausedByBackground = automatic
        jobs[index].message = "Paused"
        if current.state == .downloading || current.state == .extracting { jobs[index].resumeAvailable = true }
        if activeID == id { activeTask?.cancel() }
    }

    func resume(_ id: UUID) {
        guard let index = jobs.firstIndex(where: { $0.id == id }), jobs[index].state == .paused else { return }
        jobs[index].state = .queued
        jobs[index].pausedByBackground = false
        jobs[index].message = "Waiting its turn"
        if !queue.contains(id) { queue.append(id) }
        pump()
    }

    private func pauseForBackground() {
        backgroundPaused = true
        let ids = jobs.filter { $0.state == .queued || $0.state == .checking || $0.state == .downloading || $0.state == .extracting }.map(\.id)
        for id in ids { pause(id, automatic: true) }
    }

    private func resumeAfterBackground() {
        backgroundPaused = false
        let ids = jobs.filter { $0.state == .paused && $0.pausedByBackground }.map(\.id)
        for id in ids { resume(id) }
        pump()
    }

    func cancel(_ id: UUID) {
        queue.removeAll(where: { $0 == id })
        guard let index = jobs.firstIndex(where: { $0.id == id }) else {
            Self.cleanup(id)
            return
        }
        jobs.remove(at: index)
        if activeID == id {
            activeTask?.cancel()
        } else {
            Self.cleanup(id)
        }
    }

    func remove(_ id: UUID) {
        cancel(id)
    }

    private func update(_ id: UUID, _ change: (inout HydraDownloadJob) -> Void) {
        guard let index = jobs.firstIndex(where: { $0.id == id }) else { return }
        let previousState = jobs[index].state
        var copy = jobs[index]
        change(&copy)
        jobs[index] = copy
        guard id == activeID else { return }
        if copy.state != previousState {
            switch copy.state {
            case .downloading:
                background.updateProgressTitle("Downloading \(copy.title)", subtitle: "Hydra in Madeira")
            case .extracting:
                background.updateProgressTitle("Unpacking \(copy.title)", subtitle: "Hydra in Madeira · \(copy.message ?? "Unpacking…")")
            default:
                break
            }
        }
        let fraction = copy.totalBytes > 0 ? min(1, max(0, copy.fraction)) : 0
        let scaled: Int64
        switch copy.state {
        case .downloading:
            scaled = Int64(fraction * 8000)
        case .extracting:
            // Leave the last point for actual completion, after the folder is
            // moved out of staging and cleaned up.
            scaled = 8000 + Int64(fraction * 1999)
        default:
            return
        }
        let progress = max(backgroundProgress, min(9999, scaled))
        guard progress >= backgroundProgress else { return }
        backgroundProgress = progress
        background.progress(doneBytes: UInt64(progress), totalBytes: 10000)
    }

    private func pump() {
        guard !backgroundPaused, activeTask == nil, !queue.isEmpty else { return }
        var nextID: UUID?
        while !queue.isEmpty {
            let candidate = queue.removeFirst()
            if let job = jobs.first(where: { $0.id == candidate }), job.state == .queued {
                nextID = candidate
                break
            }
        }
        guard let id = nextID, let job = jobs.first(where: { $0.id == id }) else { return }
        activeID = id
        backgroundProgress = 0
        update(id) { $0.state = .checking; $0.message = "Checking links…" }
        background.downloadStarted(appID: 0, name: job.title)
        activeTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.run(id)
        }
    }

    private func run(_ id: UUID) async {
        let title = jobs.first(where: { $0.id == id })?.title ?? "Hydra download"
        var outcome: SteamDownloadBackground.Outcome = .failed("Download stopped.")
        do {
            try await perform(id)
            outcome = .completed
        } catch is CancellationError {
            if let current = jobs.first(where: { $0.id == id }), current.state == .paused {
                outcome = .paused
                HydraLog.event("download paused")
            } else {
                Self.cleanup(id)
                outcome = .paused
                HydraLog.event("download cancelled")
            }
        } catch {
            if let current = jobs.first(where: { $0.id == id }), current.state == .paused {
                outcome = .paused
                HydraLog.event("download paused")
            } else if Task.isCancelled || jobs.first(where: { $0.id == id }) == nil || (error as? URLError)?.code == .cancelled {
                Self.cleanup(id)
                outcome = .paused
                HydraLog.event("download cancelled")
            } else {
                Self.cleanup(id)
                let message = error.localizedDescription
                update(id) {
                    $0.state = .failed
                    $0.message = message
                }
                outcome = .failed(message)
                let reason = (error as? HydraError)?.errorDescription ?? message
                HydraLog.event("download failed: \(String(reason.prefix(100)))")
            }
        }
        activeID = nil
        activeTask = nil
        if case .completed = outcome {
            backgroundProgress = 10000
            background.progress(doneBytes: 10000, totalBytes: 10000)
        }
        let queueEmpty = !jobs.contains(where: { $0.state == .queued })
        background.downloadEnded(appID: 0, name: title, outcome: outcome, queueEmpty: queueEmpty)
        pump()
    }

    private static func cleanup(_ id: UUID) {
        let fm = FileManager.default
        try? fm.removeItem(at: HydraStoreFiles.jobTemp(id))
        try? fm.removeItem(at: HydraStoreFiles.jobStaging(id))
        let stagingRoot = HydraStoreFiles.stagingRoot
        if let names = try? fm.contentsOfDirectory(atPath: stagingRoot.path) {
            for name in names where name.hasPrefix(".hydra-flatten-") || name.hasPrefix(".hydra-part-") {
                try? fm.removeItem(at: stagingRoot.appendingPathComponent(name))
            }
            let left = (try? fm.contentsOfDirectory(atPath: stagingRoot.path)) ?? []
            if left.isEmpty { try? fm.removeItem(at: stagingRoot) }
        }
    }

    private func perform(_ id: UUID) async throws {
        guard let job = jobs.first(where: { $0.id == id }) else { throw CancellationError() }
        let fm = FileManager.default
        try Task.checkCancellation()
        HydraStoreFiles.prepare()
        let temp = HydraStoreFiles.jobTemp(id)
        let staging = HydraStoreFiles.jobStaging(id)
        let resuming = job.resumeAvailable
        if !resuming { try? fm.removeItem(at: temp) }
        try? fm.removeItem(at: staging)
        try fm.createDirectory(at: temp, withIntermediateDirectories: true)
        try fm.createDirectory(at: staging.deletingLastPathComponent(), withIntermediateDirectories: true)

        // Resolve source: TorBox cache first for a torrent/magnet, else direct.
        update(id) { $0.state = .checking; $0.message = "Checking links…" }
        var plan: HydraResolvedPlan?
        let token = HydraTorBoxKeyStore.load()
        if let token, !job.download.magnets.isEmpty {
            for magnet in job.download.magnets {
                try Task.checkCancellation()
                do {
                    if let manifest = try await HydraTorBoxClient(token: token).cachedManifest(
                        for: magnet, magnetName: HydraTorBoxClient.magnetName(magnet)
                    ) {
                        plan = .torBox(manifest)
                        break
                    }
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    HydraLog.event("torbox check unavailable; trying direct link")
                }
            }
        }
        if plan == nil, !job.download.directAttempts.isEmpty {
            plan = .direct(attempts: job.download.directAttempts)
        }
        guard let plan else {
            if !job.download.magnets.isEmpty {
                throw HydraError.message(token == nil
                    ? "This version is a torrent. Connect TorBox in Hydra settings to download it, or choose a version with a direct link."
                    : "This torrent is not cached on TorBox and has no direct link. Choose another version or source.")
            }
            throw HydraError.noDownloadLink
        }

        switch plan {
        case .torBox(let manifest):
            try checkSpace(estimatedDownload: manifest.totalSize, archiveLikely: manifest.archiveOnly || manifest.files.count == 1)
            try await downloadFromTorBox(id: id, job: job, manifest: manifest, temp: temp, staging: staging)
        case .direct(let attempts):
            try checkSpace(estimatedDownload: HydraFormat.bytes(job.download.fileSize) ?? 0,
                           archiveLikely: attempts.contains { group in
                               group.contains { raw in HydraFiles.isArchiveName(raw) || HydraHosterResolver.isHoster(raw) }
                           })
            try await downloadDirect(id: id, job: job, attempts: attempts, temp: temp, staging: staging)
        }

        // Put the download in place. A manual direct link keeps non-archive
        // files as files directly in drive_c/Hydra; archives (and regular feed
        // games) become a named folder under drive_c/Hydra.
        let currentJob = jobs.first(where: { $0.id == id }) ?? job
        let folderRoot = HydraStoreFiles.gamesRoot
        try fm.createDirectory(at: folderRoot, withIntermediateDirectories: true)
        if currentJob.isDirectLink && !currentJob.stagedFromArchive {
            let entries = try fm.contentsOfDirectory(at: staging, includingPropertiesForKeys: [.isDirectoryKey], options: [])
            guard !entries.isEmpty else { throw HydraError.message("The download produced an empty file.") }
            for entry in entries {
                try Task.checkCancellation()
                let name = HydraFiles.uniqueFileName(named: entry.lastPathComponent, in: folderRoot)
                try fm.moveItem(at: entry, to: folderRoot.appendingPathComponent(name))
            }
            try? fm.removeItem(at: staging)
            Self.cleanup(id)
            jobs.removeAll(where: { $0.id == id })
            HydraLog.event("direct file kept in Hydra folder")
            return
        }
        let metaKey = HydraStore.shared.game(job.gameID)?.metadataKey
        let meta = metaKey.flatMap { HydraStore.shared.metadata[$0] }
        let displayTitle = meta?.title ?? job.title
        let folderName = HydraFiles.uniqueFolder(named: displayTitle, in: folderRoot)
        let finalFolder = folderRoot.appendingPathComponent(folderName, isDirectory: true)
        try Task.checkCancellation()
        let flatten = Task.detached(priority: .userInitiated) {
            try HydraDownloadStaging.flattenSingleFolder(staging)
        }
        try await flatten.value
        try Task.checkCancellation()
        try fm.moveItem(at: staging, to: finalFolder)
        Self.cleanup(id)
        jobs.removeAll(where: { $0.id == id })
        HydraLog.event("extracted to Hydra folder")
    }

    private func checkSpace(estimatedDownload: Int64, archiveLikely: Bool) throws {
        let estimated = max(0, estimatedDownload)
        if estimated == 0 {
            let free = HydraFiles.freeSpace(at: HydraStoreFiles.drive) ?? Int64.max
            let minimum: Int64 = 512 << 20
            if free < minimum { throw HydraError.diskSpace(needed: minimum - free) }
            return
        }
        let factor: Int64 = archiveLikely ? 3 : 2
        let wanted = estimated > (Int64.max / factor) ? Int64.max : estimated * factor
        if let free = HydraFiles.freeSpace(at: HydraStoreFiles.drive), free < wanted {
            throw HydraError.diskSpace(needed: wanted - free)
        }
    }

    // MARK: TorBox path

    private func downloadFromTorBox(id: UUID, job: HydraDownloadJob, manifest: HydraTorBoxManifest,
                                    temp: URL, staging: URL, web: Bool = false) async throws {
        let fm = FileManager.default
        update(id) {
            $0.state = .downloading
            $0.provider = web ? "TorBox web" : "TorBox cache"
            $0.totalBytes = manifest.totalSize
            $0.doneBytes = 0
            $0.message = web ? "Downloading from TorBox…" : "Downloading from TorBox cache…"
        }
        let client = HydraTorBoxClient(token: HydraTorBoxKeyStore.load() ?? "")
        let started = Date()
        let resuming = job.resumeAvailable
        let workers = HydraSettings.torBoxWorkerCount
        var completed: Int64 = 0
        for (index, file) in manifest.files.enumerated() {
            try Task.checkCancellation()
            if index > 0 { try await Task.sleep(nanoseconds: 250_000_000) }
            let link: URL
            if web {
                link = try await client.webLink(webID: manifest.torrentID, fileID: file.id)
            } else {
                link = try await client.link(torrentID: manifest.torrentID, fileID: file.id)
            }
            guard let relative = HydraFiles.safeRelativePath(file.path) else {
                throw HydraError.unsafePath(file.path)
            }
            let destination = temp.appendingPathComponent(relative)
            try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            let base = completed
            try await HydraHTTP.download(url: link, to: destination, workers: workers, expectedSize: file.size, resume: resuming) { done, _ in
                Task { @MainActor [weak self] in
                    let elapsed = max(0.05, Date().timeIntervalSince(started))
                    self?.update(id) {
                        $0.doneBytes = min(manifest.totalSize, base + done)
                        $0.totalBytes = max(manifest.totalSize, $0.doneBytes)
                        $0.bytesPerSecond = Double($0.doneBytes) / elapsed
                    }
                }
            }
            let actual = ((try? fm.attributesOfItem(atPath: destination.path))?[.size] as? NSNumber)?.int64Value ?? file.size
            completed += max(0, actual)
        }
        try Task.checkCancellation()
        update(id) { $0.state = .extracting; $0.message = "Unpacking…" }
        try await stage(temp: temp, staging: staging, password: job.download.filePassword, id: id)
        try Task.checkCancellation()
        try? fm.removeItem(at: temp)
        HydraLog.event("torbox download finished files=\(manifest.files.count)")
    }

    private func downloadFromTorBoxWeb(id: UUID, job: HydraDownloadJob, link: String, token: String,
                                       temp: URL, staging: URL) async throws {
        update(id) {
            $0.state = .checking
            $0.provider = "TorBox web"
            $0.doneBytes = 0
            $0.totalBytes = HydraFormat.bytes(job.download.fileSize) ?? 0
            $0.bytesPerSecond = 0
            $0.message = "Checking TorBox cache…"
        }
        let client = HydraTorBoxClient(token: token)
        let manifest = try await client.webManifest(link: link, name: job.title, password: job.download.filePassword) { status in
            Task { @MainActor [weak self] in
                self?.update(id) {
                    if $0.state == .checking { $0.message = status }
                }
            }
        }
        try Task.checkCancellation()
        try await downloadFromTorBox(id: id, job: job, manifest: manifest, temp: temp, staging: staging, web: true)
    }

    // MARK: direct path

    private func downloadDirect(id: UUID, job: HydraDownloadJob, attempts: [[String]], temp: URL, staging: URL) async throws {
        let fm = FileManager.default
        let workers = HydraSettings.workerCount
        let started = Date()
        let resumingJob = job.resumeAvailable
        var lastError: Error = HydraError.noDownloadLink
        for (attemptIndex, urls) in attempts.enumerated() {
            try Task.checkCancellation()
            let resumingAttempt = resumingJob && attemptIndex == 0
            if !resumingAttempt { try? fm.removeItem(at: temp) }
            try? fm.removeItem(at: staging)
            try fm.createDirectory(at: temp, withIntermediateDirectories: true)
            try fm.createDirectory(at: staging, withIntermediateDirectories: true)
            update(id) {
                $0.state = .downloading
                $0.provider = "Direct"
                if !resumingAttempt {
                    $0.doneBytes = 0
                    $0.bytesPerSecond = 0
                }
                $0.totalBytes = HydraFormat.bytes(job.download.fileSize) ?? 0
                $0.message = "Downloading directly…"
            }
            do {
                var effectiveURLs = urls
                if urls.count == 1, let raw = urls.first, let hosterURL = URL(string: raw),
                   let hosterKind = HydraHosterResolver.kind(for: hosterURL) {
                    switch hosterKind {
                    case .torBox:
                        guard let token = HydraTorBoxKeyStore.load(), !token.isEmpty else {
                            throw HydraError.message("This link is hosted on \(hosterURL.host ?? "a file hoster"). Connect TorBox in Hydra Settings to download it.")
                        }
                        try await downloadFromTorBoxWeb(id: id, job: job, link: raw, token: token, temp: temp, staging: staging)
                        try Task.checkCancellation()
                        try? fm.removeItem(at: temp)
                        return
                    case .fileKeeper, .megaDB:
                        update(id) {
                            $0.state = .checking
                            $0.provider = "Direct"
                            $0.doneBytes = 0
                            $0.totalBytes = HydraFormat.bytes(job.download.fileSize) ?? 0
                            $0.bytesPerSecond = 0
                            $0.message = "Resolving file hoster…"
                        }
                        let resolved = try await HydraHosterResolver.resolveLocal(url: hosterURL) { status in
                            Task { @MainActor [weak self] in
                                self?.update(id) {
                                    if $0.state == .checking { $0.message = status }
                                }
                            }
                        }
                        effectiveURLs = [resolved.absoluteString]
                        update(id) { $0.state = .downloading; $0.provider = "Direct"; $0.message = "Downloading directly…" }
                    case .unsupported(let name):
                        throw HydraError.message("\(name) links aren't supported. Choose another version or source.")
                    }
                }
                var completed: Int64 = 0
                var usedNames = Set<String>()
                for (partIndex, raw) in effectiveURLs.enumerated() {
                    try Task.checkCancellation()
                    guard let url = URL(string: raw), url.scheme?.lowercased() == "https" || url.scheme?.lowercased() == "http" else {
                        throw HydraError.message("Invalid download link.")
                    }
                    var name = HydraFiles.filename(from: url, fallback: "file-\(partIndex + 1)")
                    if usedNames.contains(name.lowercased()) {
                        let ext = (name as NSString).pathExtension
                        let stem = (name as NSString).deletingPathExtension
                        name = HydraFiles.safeName("\(stem)-\(partIndex + 1)" + (ext.isEmpty ? "" : "." + ext), fallback: "file-\(partIndex + 1)")
                    }
                    usedNames.insert(name.lowercased())
                    let destination = temp.appendingPathComponent(name)
                    let base = completed
                    let expected = effectiveURLs.count == 1 ? HydraFormat.bytes(job.download.fileSize) : nil
                    try await HydraHTTP.download(url: url, to: destination, workers: workers, expectedSize: expected, resume: resumingAttempt) { done, total in
                        Task { @MainActor [weak self] in
                            let elapsed = max(0.05, Date().timeIntervalSince(started))
                            self?.update(id) {
                                let now = base + done
                                $0.doneBytes = now
                                if $0.totalBytes == 0, total > 0 { $0.totalBytes = total }
                                $0.bytesPerSecond = Double(now) / elapsed
                            }
                        }
                    }
                    completed += ((try? fm.attributesOfItem(atPath: destination.path))?[.size] as? NSNumber)?.int64Value ?? 0
                }
                try Task.checkCancellation()
                update(id) { $0.state = .extracting; $0.message = "Unpacking…" }
                try await stage(temp: temp, staging: staging, password: job.download.filePassword, id: id)
                try Task.checkCancellation()
                try? fm.removeItem(at: temp)
                HydraLog.event("direct download finished parts=\(effectiveURLs.count)")
                return
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                if Task.isCancelled { throw CancellationError() }
                lastError = error
                HydraLog.event("direct attempt failed (\(attemptIndex + 1)/\(attempts.count))")
            }
        }
        throw lastError
    }

    @discardableResult
    private func stage(temp: URL, staging: URL, password: String?, id: UUID) async throws -> Bool {
        let archiveLabel = HydraDownloadStaging.archiveLabel(in: temp)
        update(id) {
            $0.state = .extracting
            $0.message = archiveLabel.isEmpty ? "Unpacking…" : "Unpacking \(archiveLabel)…"
            $0.doneBytes = 0
            $0.totalBytes = 0
        }
        let progress: (UInt64, UInt64) -> Void = { done, total in
            Task { @MainActor [weak self] in
                self?.update(id) {
                    if total > 0 {
                        $0.doneBytes = Int64(min(done, UInt64(Int64.max)))
                        $0.totalBytes = Int64(min(total, UInt64(Int64.max)))
                    }
                }
            }
        }
        let passwordValue = password
        let didExtract = try await Task.detached(priority: .userInitiated) {
            try HydraDownloadStaging.prepare(temp: temp, staging: staging, password: passwordValue, progress: progress)
        }.value
        update(id) { $0.stagedFromArchive = didExtract }
        return didExtract
    }
}
