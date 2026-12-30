// SPDX-License-Identifier: GPL-3.0-or-later
// Fork-only Luaing state: Discord/LuaTools login, Steam search and adding a
// LuaTools game to the Steam library as not installed. The actual download is
// done later from Stores -> Steam through Madeira's normal Steam downloader.

import Foundation
import SwiftUI

@MainActor
final class LuaingStore: ObservableObject {
    static let shared = LuaingStore()

    @Published var query = ""
    @Published private(set) var results: [LuaingSearchResult] = []
    @Published private(set) var searching = false
    @Published var searchError = ""
    @Published private(set) var signedIn = false
    @Published private(set) var accountEmail: String?
    @Published var authError = ""
    @Published var authBusy = false
    @Published var errorMessage = ""
    @Published var jobs: [LuaingJob] = []
    @Published private(set) var addedIDs: Set<Int> = []
    @Published var updateStatus = ""
    @Published private(set) var checkingUpdates = false

    private var searchTask: Task<Void, Never>?
    private var started = false

    private init() {}

    func start() async {
        addedIDs = LuaingLibrary.shared.addedAppIDs()
        guard !started else { return }
        started = true
        guard LuaingAuthStore.load() != nil else { return }
        do {
            let session = try await LuaingClient.validSession()
            signedIn = true
            accountEmail = session.email
        } catch {
            signedIn = false
            accountEmail = nil
        }
    }

    func refreshAdded() {
        addedIDs = LuaingLibrary.shared.addedAppIDs()
    }

    func isAdded(_ appID: Int) -> Bool {
        addedIDs.contains(appID)
    }

    func signIn(code: String) async {
        guard !authBusy else { return }
        authBusy = true
        authError = ""
        defer { authBusy = false }
        do {
            let session = try await LuaingClient.signIn(code: code)
            signedIn = true
            accountEmail = session.email
        } catch {
            authError = error.localizedDescription
        }
    }

    func signOut() {
        LuaingAuthStore.delete()
        signedIn = false
        accountEmail = nil
    }

    func scheduleSearch() {
        searchTask?.cancel()
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty {
            results = []
            searching = false
            searchError = ""
            return
        }
        searchTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 350_000_000)
            guard !Task.isCancelled else { return }
            await self?.searchNow()
        }
    }

    func searchNow() async {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            results = []
            searching = false
            return
        }
        searching = true
        searchError = ""
        do {
            let found = try await LuaingClient.searchSteam(text)
            if query.trimmingCharacters(in: .whitespacesAndNewlines) == text {
                results = found
            }
        } catch {
            if !Task.isCancelled { searchError = error.localizedDescription }
        }
        searching = false
    }

    func sources(for appID: Int) async -> [String] {
        var names = await LuaingClient.sources(appID: appID)
        if let key = LuaingKeychain.load(.hubcap), !key.isEmpty,
           !names.contains(where: { $0.caseInsensitiveCompare(LuaingClient.hubcapSource) == .orderedSame }) {
            names.append(LuaingClient.hubcapSource)
        }
        return names
    }

    func hubcapKey() -> String {
        LuaingKeychain.load(.hubcap) ?? ""
    }

    func saveHubcapKey(_ key: String) {
        LuaingKeychain.save(key, for: .hubcap)
    }

    func clearHubcapKey() {
        LuaingKeychain.delete(.hubcap)
    }

    func luaCloudKey() -> String {
        LuaingKeychain.load(.luaCloud) ?? ""
    }

    func fetchLuaCloudKey() async throws -> String {
        let session = try await LuaingClient.validSession()
        signedIn = true
        accountEmail = session.email
        let key = try await LuaingClient.fetchLuaCloudKey(token: session.accessToken)
        LuaingKeychain.save(key, for: .luaCloud)
        return key
    }

    func cloudRedirectEnabled() -> Bool {
        LuaingClient.cloudRedirectEnabled()
    }

    func enableCloudSaves(luaCloudKey: String) async throws {
        let trimmed = luaCloudKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let key: String
        if trimmed.isEmpty {
            key = try await fetchLuaCloudKey()
        } else {
            key = trimmed
        }
        _ = try LuaingClient.applyLuaCloud(token: key)
        try await LuaingClient.installCloudRedirect()
        updateStatus = "LuaCloud cloud saves enabled. Restart Steam to load CloudRedirect."
    }

    func disableCloudSaves() throws {
        try LuaingClient.disableCloudRedirect()
        updateStatus = "LuaCloud cloud saves disabled. Restart Steam to apply."
    }

    func hasActiveJob(for appID: Int) -> Bool {
        jobs.contains { job in
            guard job.appID == appID else { return false }
            if case .preparing = job.state { return true }
            return false
        }
    }

    private func setMessage(_ id: UUID, _ message: String, state: LuaingJob.State? = nil) {
        guard let index = jobs.firstIndex(where: { $0.id == id }) else { return }
        jobs[index].message = message
        if let state { jobs[index].state = state }
    }

    /// Fetch LuaTools' .lua and depot manifests, save them, write the Steam
    /// prefix files, and register the app in Madeira's Steam library list as
    /// not installed. No game depots are downloaded here.
    func addToLibrary(game: LuaingSearchResult, preferredSource: String = "Auto") async {
        guard !hasActiveJob(for: game.id) else {
            errorMessage = "This game is already being added."
            return
        }
        errorMessage = ""
        var job = LuaingJob(appID: game.id, title: game.name)
        job.message = "Starting…"
        jobs.insert(job, at: 0)
        let jobID = job.id

        do {
            let session = try await LuaingClient.validSession()
            signedIn = true
            accountEmail = session.email

            setMessage(jobID, "Fetching LuaTools .lua…")
            let loaded = try await LuaingClient.downloadLuaPackAuto(appID: game.id,
                                                                     preferred: preferredSource,
                                                                     gameName: game.name,
                                                                     token: session.accessToken)
            let pack = loaded.pack
            let usedSource = loaded.source
            guard let lua = LuaingLuaFile.parse(pack.luaText, fallbackAppID: UInt32(game.id)) else {
                throw LuaingError.message("Could not parse the LuaTools .lua file.")
            }
            guard !lua.depots.isEmpty else {
                throw LuaingError.message("No Windows depot keys were found in the LuaTools .lua file.")
            }

            var addedDepots: [LuaingAddedDepot] = []
            var manifests: [String: Data] = [:]
            for depot in lua.depots {
                guard let key = depot.key else {
                    throw LuaingError.message("Depot \(depot.depotID) has an invalid key.")
                }
                let data: Data
                if let bundled = pack.manifestData(depotID: depot.depotID, manifestID: depot.manifestID) {
                    data = bundled
                } else {
                    setMessage(jobID, "Fetching depot \(depot.depotID) manifest…")
                    data = try await LuaingClient.fetchManifest(depotID: depot.depotID,
                                                                 manifestID: depot.manifestID,
                                                                 token: session.accessToken)
                }
                manifests["\(depot.depotID)_\(depot.manifestID).manifest"] = data
                addedDepots.append(LuaingAddedDepot(depotID: depot.depotID,
                                                     manifestID: depot.manifestID,
                                                     keyHex: key.hexString,
                                                     size: depot.size))
            }

            let safeName = SteamInstallFiles.safeFolderName(game.name.isEmpty ? "app_\(game.id)" : game.name)
            let installDir = safeName.isEmpty ? "app_\(game.id)" : safeName

            setMessage(jobID, "Writing LuaTools files to Wine Steam…")
            try LuaingClient.writeLuaFiles(pack: LuaingLuaPack(luaText: pack.luaText, manifestFiles: manifests),
                                           appID: game.id, manifests: manifests)

            let record = LuaingAddedGame(appID: UInt32(game.id), name: game.name, installDir: installDir,
                                         source: usedSource, addedAt: Date(), depots: addedDepots,
                                         luaText: pack.luaText)
            try LuaingLibrary.shared.add(record, manifests: manifests)
            addedIDs.insert(game.id)
            SteamOwnedLibrary.shared.luaingDidChange()
            markChecked(game.id)
            setMessage(jobID, "Added to Steam library. Open Stores → Steam and tap Download.", state: .done)
        } catch {
            setMessage(jobID, error.localizedDescription, state: .failed(error.localizedDescription))
            errorMessage = error.localizedDescription
        }
    }


    private func lastChecked(_ appID: Int) -> Date? {
        UserDefaults.standard.object(forKey: "madeira.luaing.checked.\(appID)") as? Date
    }

    private func markChecked(_ appID: Int) {
        UserDefaults.standard.set(Date(), forKey: "madeira.luaing.checked.\(appID)")
    }

    /// Check LuaTools for newer depot keys/manifests of games added through
    /// Luaing. Changed records are saved and written to Wine Steam; an installed
    /// game then shows the normal Update badge/button under Stores -> Steam.
    /// Automatic checks are throttled per game because LuaTools limits the
    /// standard manifest endpoint per day; a manual Check for Updates forces it.
    func refreshAddedGames(force: Bool = false) async {
        guard !checkingUpdates else { return }
        let added = LuaingLibrary.shared.allGames()
        guard !added.isEmpty else {
            if force { updateStatus = "No Luaing games added yet." }
            return
        }
        guard LuaingAuthStore.load() != nil else {
            if force { updateStatus = "Sign in to LuaTools to check for updates." }
            return
        }
        checkingUpdates = true
        updateStatus = "Checking Luaing updates…"
        defer { checkingUpdates = false }

        var changedNames: [String] = []
        var failures: [String] = []
        do {
            let session = try await LuaingClient.validSession()
            signedIn = true
            accountEmail = session.email
            for game in added {
                if !force, let checked = lastChecked(game.id), Date().timeIntervalSince(checked) < 24 * 60 * 60 {
                    continue
                }
                if hasActiveJob(for: game.id) { continue }
                do {
                    let loaded = try await LuaingClient.downloadLuaPackAuto(appID: game.id,
                                                                             preferred: game.source,
                                                                             gameName: game.name,
                                                                             token: session.accessToken)
                    let pack = loaded.pack
                    let usedSource = loaded.source
                    guard let lua = LuaingLuaFile.parse(pack.luaText, fallbackAppID: game.appID) else {
                        throw LuaingError.message("Could not parse the LuaTools .lua file.")
                    }
                    guard !lua.depots.isEmpty else {
                        throw LuaingError.message("No Windows depot keys were found in the LuaTools .lua file.")
                    }
                    let oldByID = Dictionary(uniqueKeysWithValues: game.depots.map { ($0.depotID, $0) })
                    var changed = oldByID.count != lua.depots.count
                    var newDepots: [LuaingAddedDepot] = []
                    for depot in lua.depots {
                        guard let key = depot.key else {
                            throw LuaingError.message("Depot \(depot.depotID) has an invalid key.")
                        }
                        let hex = key.hexString
                        let old = oldByID[depot.depotID]
                        if old?.manifestID != depot.manifestID
                            || old?.keyHex.lowercased() != hex.lowercased()
                            || old?.size != depot.size {
                            changed = true
                        }
                        newDepots.append(LuaingAddedDepot(depotID: depot.depotID,
                                                           manifestID: depot.manifestID,
                                                           keyHex: hex,
                                                           size: depot.size))
                    }
                    guard changed else {
                        markChecked(game.id)
                        continue
                    }
                    var newManifests: [String: Data] = [:]
                    for depot in lua.depots {
                        let name = "\(depot.depotID)_\(depot.manifestID).manifest"
                        let data: Data
                        if let old = oldByID[depot.depotID], old.manifestID == depot.manifestID,
                           let existing = try? LuaingLibrary.shared.manifestData(for: game, depot: old) {
                            data = existing
                        } else if let bundled = pack.manifestData(depotID: depot.depotID, manifestID: depot.manifestID) {
                            data = bundled
                        } else {
                            data = try await LuaingClient.fetchManifest(depotID: depot.depotID,
                                                                         manifestID: depot.manifestID,
                                                                         token: session.accessToken)
                        }
                        newManifests[name] = data
                    }
                    let updated = LuaingAddedGame(appID: game.appID, name: game.name, installDir: game.installDir,
                                                  source: usedSource, addedAt: game.addedAt, depots: newDepots,
                                                  luaText: pack.luaText)
                    try LuaingLibrary.shared.add(updated, manifests: newManifests)
                    try? LuaingClient.writeLuaFiles(pack: LuaingLuaPack(luaText: pack.luaText, manifestFiles: newManifests),
                                                    appID: game.id, manifests: newManifests)
                    markChecked(game.id)
                    changedNames.append(game.name)
                } catch {
                    failures.append("\(game.name): \(error.localizedDescription)")
                }
            }
        } catch {
            updateStatus = error.localizedDescription
            return
        }
        if !changedNames.isEmpty {
            addedIDs = LuaingLibrary.shared.addedAppIDs()
            SteamOwnedLibrary.shared.luaingDidChange()
        }
        var parts: [String] = []
        if !changedNames.isEmpty {
            let plural = changedNames.count == 1 ? "" : "s"
            parts.append("Updated \(changedNames.count) Luaing game\(plural). Open Stores → Steam to install updates.")
        } else if failures.isEmpty {
            parts.append("All Luaing games are up to date.")
        }
        if !failures.isEmpty {
            parts.append("Could not check: " + failures.joined(separator: "; "))
        }
        updateStatus = parts.joined(separator: " ")
    }

    func removeFromLibrary(appID: Int) {
        LuaingLibrary.shared.remove(appID: UInt32(appID))
        addedIDs.remove(appID)
        SteamOwnedLibrary.shared.luaingDidChange()
    }
}

/// Persistent list of games added through Luaing. `SteamOwnedLibrary.listed`
/// merges these as not-installed games, and the normal Steam download path
/// uses their keys/manifests instead of asking Steam for a licence.
@MainActor
final class LuaingLibrary {
    static let shared = LuaingLibrary()

    private(set) var games: [LuaingAddedGame] = []
    private var loaded = false
    private var cachedManifests: [String: Data] = [:]
    private let fileManager = FileManager.default

    private init() {}

    private var root: URL {
        let base = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fileManager.temporaryDirectory
        return base.appendingPathComponent("Madeira", isDirectory: true)
            .appendingPathComponent("luaing", isDirectory: true)
    }

    private var indexURL: URL { root.appendingPathComponent("added.json") }

    private func manifestsFolder(appID: UInt32) -> URL {
        root.appendingPathComponent("manifests", isDirectory: true)
            .appendingPathComponent("\(appID)", isDirectory: true)
    }

    private func manifestFile(depotID: UInt32, manifestID: UInt64, appID: UInt32) -> URL {
        manifestsFolder(appID: appID).appendingPathComponent("\(depotID)_\(manifestID).manifest")
    }

    private func loadIfNeeded() {
        guard !loaded else { return }
        loaded = true
        guard let data = try? Data(contentsOf: indexURL),
              let decoded = try? JSONDecoder().decode([LuaingAddedGame].self, from: data) else { return }
        games = decoded
    }

    private func save() throws {
        try fileManager.createDirectory(at: root, withIntermediateDirectories: true)
        let data = try JSONEncoder().encode(games)
        try data.write(to: indexURL, options: .atomic)
    }

    func allGames() -> [LuaingAddedGame] {
        loadIfNeeded()
        return games
    }

    func addedAppIDs() -> Set<Int> {
        loadIfNeeded()
        return Set(games.map(\.id))
    }

    func contains(appID: Int) -> Bool {
        loadIfNeeded()
        return games.contains { $0.id == appID }
    }

    func game(appID: UInt32) -> LuaingAddedGame? {
        loadIfNeeded()
        return games.first { $0.appID == appID }
    }

    func ownedGames() -> [SteamOwnedGame] {
        loadIfNeeded()
        return games.map(\.ownedGame)
    }

    func add(_ game: LuaingAddedGame, manifests: [String: Data]) throws {
        loadIfNeeded()
        let folder = manifestsFolder(appID: game.appID)
        try fileManager.createDirectory(at: folder, withIntermediateDirectories: true)
        for depot in game.depots {
            let file = manifestFile(depotID: depot.depotID, manifestID: depot.manifestID, appID: game.appID)
            let key = "\(depot.depotID)_\(depot.manifestID).manifest"
            guard let data = manifests[key] ?? manifests.first(where: { $0.key.lowercased() == key.lowercased() })?.value else {
                throw LuaingError.message("Manifest for depot \(depot.depotID) is missing.")
            }
            try data.write(to: file, options: .atomic)
            cachedManifests[file.path] = data
        }
        if let index = games.firstIndex(where: { $0.appID == game.appID }) {
            games[index] = game
        } else {
            games.append(game)
        }
        try save()
    }

    func remove(appID: UInt32) {
        loadIfNeeded()
        games.removeAll { $0.appID == appID }
        try? fileManager.removeItem(at: manifestsFolder(appID: appID))
        try? save()
    }

    func manifestData(for game: LuaingAddedGame, depot: LuaingAddedDepot) throws -> Data {
        let file = manifestFile(depotID: depot.depotID, manifestID: depot.manifestID, appID: game.appID)
        if let cached = cachedManifests[file.path] { return cached }
        guard let data = try? Data(contentsOf: file) else {
            throw LuaingError.message("Manifest for depot \(depot.depotID) is missing. Remove \(game.name) from Luaing and add it again.")
        }
        cachedManifests[file.path] = data
        return data
    }

    func loadManifests(for game: LuaingAddedGame) throws -> [UInt32: Data] {
        var result: [UInt32: Data] = [:]
        for depot in game.depots {
            result[depot.depotID] = try manifestData(for: game, depot: depot)
        }
        return result
    }
}

private extension Data {
    var hexString: String {
        map { String(format: "%02x", $0) }.joined()
    }
}
