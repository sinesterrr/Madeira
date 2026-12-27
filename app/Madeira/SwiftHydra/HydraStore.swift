// SPDX-License-Identifier: GPL-3.0-or-later
// Fork-only Hydra store: source feeds, catalogue metadata cache, TorBox
// connection and imports waiting for a manually picked executable.

import Foundation
import SwiftUI

@MainActor
final class HydraStore: ObservableObject {
    static let shared = HydraStore()

    @Published private(set) var sources: [HydraSource] = []
    @Published private(set) var games: [HydraGame] = []
    @Published private(set) var metadata: [String: HydraGameMetadata] = [:]
    @Published private(set) var imports: [HydraImportRecord] = []
    @Published private(set) var isRefreshing = false
    @Published var error: String?
    @Published var status: String = ""
    @Published var importToChoose: HydraImportRecord?
    @Published private(set) var torBoxAccount: HydraTorBoxAccount?
    @Published private(set) var torBoxConnected = false

    private var started = false
    private var metadataQueue: [HydraGame] = []
    private var metadataQueued = Set<String>()
    private var metadataActive = 0
    private var metadataFailed = Set<String>()
    private var metadataSave: Task<Void, Never>?

    private init() {
        HydraStoreFiles.prepare()
        sources = HydraStoreFiles.read([HydraSource].self, from: HydraStoreFiles.sourcesURL) ?? []
        imports = HydraStoreFiles.read([HydraImportRecord].self, from: HydraStoreFiles.importsURL) ?? []
        metadata = HydraStoreFiles.read([String: HydraGameMetadata].self, from: HydraStoreFiles.metadataURL) ?? [:]
        torBoxConnected = HydraTorBoxKeyStore.load() != nil
    }

    // MARK: lifecycle

    func start() async {
        guard !started else { return }
        started = true
        HydraStoreFiles.prepare()
        HydraStoreFiles.sweepTemporary()
        loadCachedFeeds()
        if torBoxConnected {
            Task { @MainActor [weak self] in
                guard let self else { return }
                await self.refreshTorBoxAccount()
            }
        }
        if !sources.isEmpty { await refresh() }
        if Task.isCancelled { started = false }
    }

    var pendingImports: [HydraImportRecord] { imports.filter(\.pending) }

    func record(for gameID: String) -> HydraImportRecord? {
        imports.last(where: { record in
            guard record.gameID == gameID else { return false }
            if let id = record.libraryEntryID {
                return LibraryModel.shared.entries.contains(where: { $0.id == id })
            }
            return true
        })
    }

    func isInstalled(_ gameID: String) -> Bool {
        imports.contains(where: { record in
            guard record.gameID == gameID, let id = record.libraryEntryID else { return false }
            return LibraryModel.shared.entries.contains(where: { $0.id == id })
        })
    }

    func game(_ id: String) -> HydraGame? { games.first(where: { $0.id == id }) }

    // MARK: sources and feeds

    func addSource(urlString raw: String) async throws -> HydraSource {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed), let scheme = url.scheme?.lowercased(),
              scheme == "https" || scheme == "http", url.host?.isEmpty == false else {
            throw HydraError.badSource("enter a full http(s) link")
        }
        let cleaned = url.absoluteString
        if sources.contains(where: { $0.urlString.caseInsensitiveCompare(cleaned) == .orderedSame }) {
            throw HydraError.badSource("this source is already added")
        }
        let id = UUID()
        let fetched = await Self.fetchFeed(url: url, sourceID: id, etag: nil, fallbackName: url.host ?? "Hydra source")
        if let error = fetched.error, fetched.downloads.isEmpty {
            throw HydraError.badSource(error)
        }
        var source = HydraSource(
            id: id,
            name: fetched.name ?? url.host ?? "Hydra source",
            urlString: cleaned,
            enabled: true,
            etag: fetched.etag,
            lastFetched: fetched.downloads.isEmpty ? nil : Date(),
            lastError: fetched.error
        )
        source.name = fetched.name ?? source.name
        sources.append(source)
        saveSources()
        if let data = fetched.data {
            try? FileManager.default.createDirectory(at: HydraStoreFiles.feedsFolder, withIntermediateDirectories: true)
            try? data.write(to: HydraStoreFiles.feedURL(id), options: .atomic)
        }
        HydraLog.event("source added: \(fetched.downloads.count) downloads")
        loadCachedFeeds()
        await refresh()
        return source
    }

    func removeSource(_ id: UUID) {
        sources.removeAll(where: { $0.id == id })
        try? FileManager.default.removeItem(at: HydraStoreFiles.feedURL(id))
        saveSources()
        loadCachedFeeds()
    }

    func setSource(_ id: UUID, enabled: Bool) async {
        guard let index = sources.firstIndex(where: { $0.id == id }) else { return }
        sources[index].enabled = enabled
        saveSources()
        if enabled {
            loadCachedFeeds()
            await refresh()
        } else {
            loadCachedFeeds()
        }
    }

    func saveSources() {
        HydraStoreFiles.write(sources, to: HydraStoreFiles.sourcesURL)
    }

    private func saveImports() {
        HydraStoreFiles.write(imports, to: HydraStoreFiles.importsURL)
    }

    private func loadCachedFeeds() {
        var all: [HydraFeedDownload] = []
        for source in sources where source.enabled {
            guard let data = try? Data(contentsOf: HydraStoreFiles.feedURL(source.id)),
                  let parsed = try? HydraFeed.parse(data, sourceID: source.id, fallbackName: source.name) else { continue }
            all.append(contentsOf: parsed.downloads)
        }
        rebuildGames(from: all)
    }

    private func rebuildGames(from downloads: [HydraFeedDownload]) {
        var grouped: [String: [HydraFeedDownload]] = [:]
        for download in downloads {
            let identity: String
            if let shop = download.shop, let objectId = download.objectId, !shop.isEmpty, !objectId.isEmpty {
                identity = "\(shop):\(objectId)"
            } else {
                identity = "title:\(HydraTitle.normalize(download.title))|platform:\(download.platform?.lowercased() ?? "")"
            }
            grouped[identity, default: []].append(download)
        }
        var next: [HydraGame] = []
        for (identity, entries) in grouped {
            let sorted = entries.sorted { $0.uploadDate > $1.uploadDate }
            guard let first = sorted.first else { continue }
            let title = first.displayTitle
            let platform = first.platform
            let explicit = sorted.first(where: { $0.shop != nil && $0.objectId != nil })
            let key = HydraAPI.metadataKey(title: title, platform: platform, shop: explicit?.shop, objectId: explicit?.objectId)
            next.append(HydraGame(
                id: identity,
                title: title,
                platform: platform,
                normalizedTitle: HydraTitle.normalize(title),
                metadataKey: key,
                downloads: sorted
            ))
        }
        games = next.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        status = games.isEmpty ? "" : "\(games.count) game\(games.count == 1 ? "" : "s") from \(sources.filter(\.enabled).count) source\(sources.filter(\.enabled).count == 1 ? "" : "s")"
    }

    func refresh() async {
        guard !isRefreshing else { return }
        isRefreshing = true
        defer { isRefreshing = false }
        error = nil
        metadataFailed.removeAll()
        HydraStoreFiles.prepare()
        let snapshot = sources
        guard !snapshot.isEmpty else {
            games = []
            status = ""
            return
        }
        struct Result: Sendable {
            var sourceID: UUID
            var name: String?
            var etag: String?
            var downloads: [HydraFeedDownload]
            var error: String?
            var data: Data?
        }
        var results: [Result] = []
        await withTaskGroup(of: Result.self) { group in
            for source in snapshot where source.enabled {
                guard let url = source.url else { continue }
                let id = source.id, name = source.name, etag = source.etag
                group.addTask {
                    let fetched = await Self.fetchFeed(url: url, sourceID: id, etag: etag, fallbackName: name)
                    return Result(
                        sourceID: id,
                        name: fetched.name,
                        etag: fetched.etag,
                        downloads: fetched.downloads,
                        error: fetched.error,
                        data: fetched.data
                    )
                }
            }
            for await result in group { results.append(result) }
        }
        var all: [HydraFeedDownload] = []
        var failed = 0
        for result in results {
            if let index = sources.firstIndex(where: { $0.id == result.sourceID }) {
                if let name = result.name, !name.isEmpty { sources[index].name = name }
                if let etag = result.etag { sources[index].etag = etag }
                sources[index].lastFetched = result.downloads.isEmpty ? sources[index].lastFetched : Date()
                sources[index].lastError = result.error
                if let data = result.data {
                    try? FileManager.default.createDirectory(at: HydraStoreFiles.feedsFolder, withIntermediateDirectories: true)
                    try? data.write(to: HydraStoreFiles.feedURL(result.sourceID), options: .atomic)
                }
            }
            if let error = result.error {
                failed += 1
                HydraLog.event("source refresh issue: \(error)")
            }
            all.append(contentsOf: result.downloads)
        }
        // A source disabled before the task finished is not shown.
        let enabled = Set(sources.filter(\.enabled).map(\.id))
        all = all.filter { enabled.contains($0.sourceID) }
        // A source that failed still keeps its last cached feed for display.
        let represented = Set(all.map(\.sourceID))
        for id in enabled where !represented.contains(id) {
            if let data = try? Data(contentsOf: HydraStoreFiles.feedURL(id)),
               let parsed = try? HydraFeed.parse(data, sourceID: id, fallbackName: sources.first(where: { $0.id == id })?.name ?? "Hydra") {
                all.append(contentsOf: parsed.downloads)
            }
        }
        saveSources()
        rebuildGames(from: all)
        if failed > 0 {
            status += (status.isEmpty ? "" : " · ") + "\(failed) source\(failed == 1 ? "" : "s") had an issue"
        }
        HydraLog.event("refresh done: games=\(games.count) sources=\(snapshot.count) issues=\(failed)")
    }

    private struct FetchedFeed: Sendable {
        var name: String?
        var etag: String?
        var downloads: [HydraFeedDownload]
        var error: String?
        var data: Data?
    }

    /// Fetch one feed; on network/HTTP error, fall back to its cached copy when
    /// one exists. Raw feed data is kept only for the ETag cache (max 64 MB).
    private nonisolated static func fetchFeed(url: URL, sourceID: UUID, etag: String?, fallbackName: String) async -> FetchedFeed {
        func cached(_ message: String?) -> FetchedFeed {
            guard let data = try? Data(contentsOf: HydraStoreFiles.feedURL(sourceID)),
                  let parsed = try? HydraFeed.parse(data, sourceID: sourceID, fallbackName: fallbackName) else {
                return FetchedFeed(name: nil, etag: nil, downloads: [], error: message, data: nil)
            }
            return FetchedFeed(name: parsed.name, etag: etag, downloads: parsed.downloads, error: message, data: nil)
        }
        var request = URLRequest(url: url, timeoutInterval: 120)
        request.setValue("Madeira-Hydra/1.0", forHTTPHeaderField: "User-Agent")
        request.setValue("true", forHTTPHeaderField: "x-hydra-api")
        request.setValue("application/json, */*", forHTTPHeaderField: "Accept")
        if let etag, !etag.isEmpty { request.setValue(etag, forHTTPHeaderField: "If-None-Match") }
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                return cached("the source did not answer like a web page")
            }
            if http.statusCode == 304 {
                return cached(nil)
            }
            guard (200..<300).contains(http.statusCode) else {
                return cached("the source answered with HTTP \(http.statusCode)")
            }
            guard data.count <= 64 << 20 else { return cached("the source file is larger than 64 MB") }
            do {
                let parsed = try HydraFeed.parse(data, sourceID: sourceID, fallbackName: fallbackName)
                let newETag = http.value(forHTTPHeaderField: "ETag") ?? http.value(forHTTPHeaderField: "etag")
                return FetchedFeed(name: parsed.name, etag: newETag, downloads: parsed.downloads, error: nil, data: data)
            } catch {
                return cached(error.localizedDescription)
            }
        } catch {
            if error is CancellationError { return FetchedFeed(name: nil, etag: nil, downloads: [], error: nil, data: nil) }
            return cached("the source could not be reached")
        }
    }

    // MARK: catalogue metadata

    func requestMetadata(for gameID: String) {
        guard let game = self.game(gameID) else { return }
        let key = game.metadataKey
        guard metadata[key] == nil, !metadataQueued.contains(key), !metadataFailed.contains(key) else { return }
        metadataQueued.insert(key)
        metadataQueue.append(game)
        pumpMetadata()
    }

    private func pumpMetadata() {
        guard metadataActive < 3, !metadataQueue.isEmpty else { return }
        let game = metadataQueue.removeFirst()
        metadataQueued.remove(game.metadataKey)
        guard metadata[game.metadataKey] == nil, !metadataFailed.contains(game.metadataKey) else {
            pumpMetadata()
            return
        }
        metadataActive += 1
        Task { @MainActor [weak self] in
            let result: HydraGameMetadata?
            do {
                result = try await HydraAPI.metadata(for: game)
            } catch {
                result = nil
            }
            guard let self else { return }
            self.metadataActive -= 1
            if let result {
                self.metadata[result.key] = result
                self.scheduleMetadataSave()
            } else {
                self.metadataFailed.insert(game.metadataKey)
            }
            self.pumpMetadata()
        }
    }

    /// Loads the long description only when the detail sheet opens.
    func loadDescription(for gameID: String) async {
        guard let game = self.game(gameID) else { return }
        if metadata[game.metadataKey] == nil {
            if let result = try? await HydraAPI.metadata(for: game) {
                metadata[result.key] = result
                scheduleMetadataSave()
            }
        }
        guard var item = metadata[game.metadataKey], let shop = item.shop, let objectId = item.objectId,
              (item.description ?? "").isEmpty else { return }
        if let details = try? await HydraAPI.shopDetails(shop: shop, objectId: objectId) {
            item.description = details.description
            if item.genres.isEmpty { item.genres = details.genres }
            metadata[game.metadataKey] = item
            scheduleMetadataSave()
        }
    }

    private func scheduleMetadataSave() {
        metadataSave?.cancel()
        metadataSave = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 800_000_000)
            guard !Task.isCancelled, let self else { return }
            let snapshot = Self.prunedMetadata(self.metadata)
            Task.detached(priority: .utility) {
                HydraStoreFiles.write(snapshot, to: HydraStoreFiles.metadataURL)
            }
        }
    }

    private nonisolated static func prunedMetadata(_ cache: [String: HydraGameMetadata]) -> [String: HydraGameMetadata] {
        guard cache.count > 1500 else { return cache }
        let sorted = cache.values.sorted { $0.fetchedAt > $1.fetchedAt }.prefix(1500)
        var result: [String: HydraGameMetadata] = [:]
        for value in sorted { result[value.key] = value }
        return result
    }

    // MARK: TorBox

    func connectTorBox(token raw: String) async throws {
        let token = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty, token.count < 512, !token.contains(where: { $0.isWhitespace }) else {
            throw HydraError.message("Enter a TorBox API token.")
        }
        let account = try await HydraTorBoxClient(token: token).account()
        guard HydraTorBoxKeyStore.save(token) else {
            throw HydraError.message("The TorBox token could not be saved in the Keychain.")
        }
        torBoxAccount = account
        torBoxConnected = true
        HydraLog.event("torbox connected")
    }

    func disconnectTorBox() {
        HydraTorBoxKeyStore.delete()
        torBoxAccount = nil
        torBoxConnected = false
        HydraLog.event("torbox disconnected")
    }

    func refreshTorBoxAccount() async {
        guard let token = HydraTorBoxKeyStore.load() else {
            torBoxConnected = false
            torBoxAccount = nil
            return
        }
        torBoxConnected = true
        if let account = try? await HydraTorBoxClient(token: token).account() {
            torBoxAccount = account
        }
    }

    // MARK: imports

    func addImport(_ record: HydraImportRecord) {
        // One pending/installed record per game+title; an older pending copy is
        // replaced only if it points at the same folder.
        imports.append(record)
        saveImports()
        importToChoose = record
    }

    func selectImport(_ record: HydraImportRecord) {
        importToChoose = record
    }

    func dismissImportChooser() {
        importToChoose = nil
    }

    func completeImport(recordID: UUID, picked: LibraryEntry) async -> Bool {
        guard let index = imports.firstIndex(where: { $0.id == recordID }) else { return false }
        var record = imports[index]
        var entry = picked
        entry.title = record.title
        if entry.arguments.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            entry.arguments = record.arguments
        }
        let asked = Date()
        if entry.coverFile == nil, let raw = record.coverURL, let url = URL(string: raw),
           let jpeg = await LibraryModel.storeCover(url),
           let name = LibraryModel.shared.placeStoreCover(jpeg, for: entry.id, asked: asked) {
            entry.coverFile = name
        }
        LibraryModel.shared.save(entry)
        record.libraryEntryID = entry.id
        record.executable = entry.relativePath
        imports[index] = record
        saveImports()
        if importToChoose?.id == record.id { importToChoose = nil }
        HydraLog.event("import program chosen")
        return true
    }

    /// Removes an extracted game that is still waiting for its program.
    func discardPending(recordID: UUID) {
        guard let index = imports.firstIndex(where: { $0.id == recordID }), imports[index].libraryEntryID == nil else { return }
        let record = imports.remove(at: index)
        if record.folder == "Hydra" || record.folder.hasPrefix("Hydra/") {
            try? FileManager.default.removeItem(at: HydraStoreFiles.drive.appendingPathComponent(record.folder, isDirectory: true))
        }
        saveImports()
        if importToChoose?.id == recordID { importToChoose = nil }
    }
}
