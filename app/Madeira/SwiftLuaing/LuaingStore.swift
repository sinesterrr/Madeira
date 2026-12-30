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

    func googleDriveConnected() -> Bool {
        LuaingClient.googleDriveConnected()
    }

    func enableGoogleDriveSaves(_ tokens: LuaingGoogleTokens) async throws {
        _ = try LuaingClient.applyGoogleDrive(tokens)
        try await LuaingClient.installCloudRedirect()
        updateStatus = "Google Drive cloud saves enabled. Restart Steam to load CloudRedirect."
    }

    func enableSavedGoogleDriveSaves() async throws {
        try LuaingClient.activateSavedGoogleDrive()
        try await LuaingClient.installCloudRedirect()
        updateStatus = "Google Drive cloud saves enabled. Restart Steam to load CloudRedirect."
    }

    func disconnectGoogleDrive() {
        LuaingClient.disconnectGoogleDriveTokens()
        updateStatus = "Google Drive tokens removed."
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
                // A Denuvo/online-fix manifest is intentionally version-pinned; leave it alone.
                if game.source == "Fix manifest" { continue }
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

/// Luaing-added games are not owned by the signed-in Steam account, so Valve's
/// client in Madeira Dock cannot confirm their licence. They launch as their own
/// program instead (SteamDirectStart, "The game"): pick the main .exe from the
/// downloaded folder and save the direct-start library entry.
@MainActor
enum LuaingLaunch {
    static func isLuaingApp(_ appID: Int) -> Bool {
        LuaingLibrary.shared.game(appID: UInt32(appID)) != nil
    }

    /// Configure and save a Luaing game for direct launch. Returns the updated
    /// entry, or nil when the installed folder has no runnable program.
    static func prepareDirectStart(_ original: LibraryEntry, appID: Int) -> LibraryEntry? {
        guard var entry = LibraryModel.shared.entries.first(where: { $0.id == original.id }) else { return nil }
        if entry.startsSteamGameDirectly, let program = entry.steamProgram, !program.isEmpty {
            return entry
        }
        let folder = MadeiraDock.drive.appendingPathComponent(entry.relativePath, isDirectory: true)
        let programs = SteamDirectStart.programs(in: folder)
        guard !programs.isEmpty else { return nil }
        let titleKey = entry.title.lowercased().filter { $0.isLetter || $0.isNumber }
        func score(_ program: String) -> Int {
            let lower = program.lowercased()
            let base = (lower as NSString).deletingPathExtension
            let baseKey = base.filter { $0.isLetter || $0.isNumber }
            var value = 0
            if !titleKey.isEmpty, baseKey.contains(titleKey) || titleKey.contains(baseKey) { value += 100 }
            if lower.contains("/") { value -= 5 }
            let bad = ["crashhandler", "unins", "uninstall", "setup", "redist", "vcredist", "dxsetup", "dotnet", "helper", "report"]
            if bad.contains(where: { lower.contains($0) }) { value -= 80 }
            return value
        }
        let ranked = programs.sorted { a, b in
            let sa = score(a), sb = score(b)
            return sa != sb ? sa > sb : a.localizedStandardCompare(b) == .orderedAscending
        }
        guard let program = ranked.first else { return nil }
        entry.steamStart = SteamDirectStart.mode
        entry.steamProgram = program
        entry.steamProgramArguments = nil
        entry.steamProgramFolder = nil
        entry.steamProgramSource = "luaing"
        entry.steamMetadataInstall = nil
        LibraryModel.shared.save(entry)
        LogStore.shared.log("[luaing] direct start app=\(appID) program=\(program) (Steam Dock cannot confirm an unowned Luaing licence)")
        return entry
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

/// Browsing and applying LuaTools fixes (Denuvo, online-fix and other tags).
/// Manual only: Manifest installs into Wine Steam; Fix extracts into the game
/// folder with backups and a revert record; Revert restores the originals.
@MainActor
final class LuaingFixesStore: ObservableObject {
    static let shared = LuaingFixesStore()

    @Published private(set) var games: [LuaingFixGame] = []
    @Published private(set) var tags: [LuaingFixTag] = []
    @Published private(set) var loading = false
    @Published var error = ""

    @Published var detailGame: LuaingFixGame?
    @Published private(set) var fixes: [LuaingFixItem] = []
    @Published private(set) var loadingFixes = false
    @Published private(set) var busyFixIDs: Set<String> = []
    @Published private(set) var appliedFixIDs: Set<String> = []
    @Published var statusMessage = ""
    @Published var statusError = ""

    private let fm = FileManager.default
    private init() {}

    func load(force: Bool = false) async {
        guard force || games.isEmpty else { return }
        guard !loading else { return }
        loading = true
        error = ""
        defer { loading = false }
        do {
            let result = try await LuaingClient.fixListings()
            games = result.games.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            tags = result.tags
        } catch {
            self.error = error.localizedDescription
        }
    }

    func open(_ game: LuaingFixGame) async {
        detailGame = game
        fixes = []
        statusMessage = ""
        statusError = ""
        refreshApplied(appID: game.appID)
        loadingFixes = true
        defer { loadingFixes = false }
        do {
            fixes = try await LuaingClient.fixes(appID: game.appID)
        } catch {
            statusError = error.localizedDescription
        }
    }

    func isInstalled(appID: Int) -> Bool {
        SteamGamesModel.shared.games.contains { $0.id == appID && $0.installed }
    }

    func isApplied(_ fixID: String) -> Bool {
        appliedFixIDs.contains(fixID)
    }

    func isBusy(_ fixID: String, slot: String) -> Bool {
        busyFixIDs.contains("\(slot):\(fixID)")
    }

    private func setBusy(_ fixID: String, slot: String, _ busy: Bool) {
        let key = "\(slot):\(fixID)"
        if busy { busyFixIDs.insert(key) } else { busyFixIDs.remove(key) }
    }

    // MARK: Paths / records

    private func gameFolder(appID: Int) -> URL? {
        guard let installed = SteamGamesModel.shared.games.first(where: { $0.id == appID && $0.installed }),
              let steamApps = try? ExternalDrives.nativeURL(installed.library) else { return nil }
        let folder = steamApps.appendingPathComponent("common", isDirectory: true)
            .appendingPathComponent(SteamInstallFiles.safeFolderName(installed.installDir), isDirectory: true)
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: folder.path, isDirectory: &isDir), isDir.boolValue else { return nil }
        return folder
    }

    private func safeFixKey(_ fixID: String) -> String {
        let clean = String(fixID.map { ch -> Character in
            if ch.isLetter || ch.isNumber || ch == "-" || ch == "_" || ch == "." { return ch }
            return "_"
        })
        return clean.isEmpty ? "fix" : String(clean.prefix(120))
    }

    private func recordDir(_ folder: URL) -> URL {
        folder.appendingPathComponent(".luatools-fix", isDirectory: true)
    }

    private func recordURL(_ folder: URL, fixID: String) -> URL {
        recordDir(folder).appendingPathComponent("\(safeFixKey(fixID)).json")
    }

    private func readRecord(_ folder: URL, fixID: String) -> LuaingFixRecord? {
        guard let data = try? Data(contentsOf: recordURL(folder, fixID: fixID)) else { return nil }
        return try? JSONDecoder().decode(LuaingFixRecord.self, from: data)
    }

    private func writeRecord(_ record: LuaingFixRecord, folder: URL) throws {
        let dir = recordDir(folder)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let data = try JSONEncoder().encode(record)
        try data.write(to: recordURL(folder, fixID: record.fixId), options: .atomic)
    }

    private func refreshApplied(appID: Int) {
        guard let folder = gameFolder(appID: appID),
              let files = try? fm.contentsOfDirectory(atPath: recordDir(folder).path) else {
            appliedFixIDs = []
            return
        }
        var ids = Set<String>()
        for name in files where name.hasSuffix(".json") {
            let url = recordDir(folder).appendingPathComponent(name)
            if let data = try? Data(contentsOf: url),
               let record = try? JSONDecoder().decode(LuaingFixRecord.self, from: data) {
                ids.insert(record.fixId)
            }
        }
        appliedFixIDs = ids
    }

    private func safeRelativePath(_ raw: String) -> String? {
        let normalized = raw.replacingOccurrences(of: "\\", with: "/")
        guard !normalized.hasPrefix("/"), !normalized.contains(":") else { return nil }
        let parts = normalized.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard !parts.isEmpty, !parts.contains(where: { $0 == "." || $0 == ".." }) else { return nil }
        guard parts.first?.lowercased() != ".luatools-fix" else { return nil }
        return parts.joined(separator: "/")
    }

    private func destination(in folder: URL, relative: String) -> URL {
        folder.appendingPathComponent(relative)
    }

    private func isSymlink(_ url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) ?? false
    }

    private func hash(_ data: Data) -> String { LuaingClient.sha256Hex(data) }

    // MARK: Download / extract helpers

    private func extractZip(_ data: Data) throws -> (root: URL, cleanup: () -> Void) {
        let base = fm.temporaryDirectory.appendingPathComponent("luaing-fix-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: base, withIntermediateDirectories: true)
        let zip = base.appendingPathComponent("fix.zip")
        try data.write(to: zip, options: .atomic)
        let out = base.appendingPathComponent("out", isDirectory: true)
        _ = try ItchArchive.unpackAny(zip, to: out)
        return (out, { try? self.fm.removeItem(at: base) })
    }

    private func isZip(_ data: Data) -> Bool {
        data.count >= 4 && data.starts(with: [0x50, 0x4b, 0x03, 0x04])
    }

    // MARK: Apply manifest fix

    func applyManifest(game: LuaingFixGame, fix: LuaingFixItem) async {
        guard !isBusy(fix.id, slot: "manifest") else { return }
        setBusy(fix.id, slot: "manifest", true)
        statusMessage = ""
        statusError = ""
        defer { setBusy(fix.id, slot: "manifest", false) }
        do {
            let session = try await LuaingClient.validSession()
            let bytes = try await LuaingClient.downloadFix(fixID: fix.id, slot: "manifest", token: session.accessToken)
            var luaText: String?
            var manifests: [String: Data] = [:]
            if isZip(bytes) {
                let extracted = try extractZip(bytes)
                defer { extracted.cleanup() }
                if let walker = fm.enumerator(at: extracted.root, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles]) {
                    for case let file as URL in walker {
                        let lower = file.lastPathComponent.lowercased()
                        let data = try Data(contentsOf: file)
                        if lower.hasSuffix(".lua"), luaText == nil {
                            luaText = String(data: data, encoding: .utf8)
                        } else if lower.hasSuffix(".manifest") {
                            manifests[file.lastPathComponent] = data
                        }
                    }
                }
            } else if let text = String(data: bytes, encoding: .utf8), !text.isEmpty {
                luaText = text
            }
            guard let luaText, !luaText.isEmpty else {
                throw LuaingError.badResponse("The fix manifest download contained no .lua file.")
            }
            let lua = LuaingLuaFile.parse(luaText, fallbackAppID: UInt32(game.appID))
            if let lua {
                for depot in lua.depots {
                    let key = "\(depot.depotID)_\(depot.manifestID).manifest"
                    if manifests[key] != nil || manifests.keys.contains(where: { $0.lowercased() == key.lowercased() }) { continue }
                    let data = try await LuaingClient.fetchManifest(depotID: depot.depotID,
                                                                    manifestID: depot.manifestID,
                                                                    token: session.accessToken)
                    manifests[key] = data
                }
            }
            try LuaingClient.writeLuaFiles(pack: LuaingLuaPack(luaText: luaText, manifestFiles: manifests),
                                           appID: game.appID, manifests: manifests)
            if let lua, !lua.depots.isEmpty {
                let existing = LuaingLibrary.shared.game(appID: UInt32(game.appID))
                let installDir = existing?.installDir ?? SteamInstallFiles.safeFolderName(game.name.isEmpty ? "app_\(game.appID)" : game.name)
                let depots = lua.depots.compactMap { depot -> LuaingAddedDepot? in
                    guard let key = depot.key else { return nil }
                    return LuaingAddedDepot(depotID: depot.depotID, manifestID: depot.manifestID,
                                            keyHex: key.hexString, size: depot.size)
                }
                if !depots.isEmpty {
                    let record = LuaingAddedGame(appID: UInt32(game.appID),
                                                 name: existing?.name ?? game.name,
                                                 installDir: installDir,
                                                 source: "Fix manifest",
                                                 addedAt: existing?.addedAt ?? Date(),
                                                 depots: depots,
                                                 luaText: luaText)
                    try LuaingLibrary.shared.add(record, manifests: manifests)
                    LuaingStore.shared.refreshAdded()
                    SteamOwnedLibrary.shared.luaingDidChange()
                }
            }
            statusMessage = "Manifest installed for \(game.name). Use Stores → Steam to download/update."
        } catch {
            statusError = error.localizedDescription
        }
    }

    // MARK: Apply / revert game-file fix

    func applyFix(game: LuaingFixGame, fix: LuaingFixItem) async {
        guard !isBusy(fix.id, slot: "fix") else { return }
        setBusy(fix.id, slot: "fix", true)
        statusMessage = ""
        statusError = ""
        defer { setBusy(fix.id, slot: "fix", false) }
        do {
            guard let folder = gameFolder(appID: game.appID) else {
                throw LuaingError.message("Install \(game.name) first, then apply the fix.")
            }
            if let current = LibraryModel.shared.activeEntry, current.steamAppID == game.appID {
                throw LuaingError.message("Quit \(game.name) before applying the fix.")
            }
            if readRecord(folder, fixID: fix.id) != nil {
                throw LuaingError.message("This fix is already applied. Revert it first.")
            }
            let session = try await LuaingClient.validSession()
            let bytes = try await LuaingClient.downloadFix(fixID: fix.id, slot: "fix", token: session.accessToken)
            guard isZip(bytes) else {
                throw LuaingError.badResponse("The fix download was not a zip archive.")
            }
            let counts = try applyZip(bytes, to: folder, fixID: fix.id, appID: game.appID)
            refreshApplied(appID: game.appID)
            statusMessage = "Fix applied: \(counts.modified) file(s) modified, \(counts.added) added. You can revert it below."
        } catch {
            statusError = error.localizedDescription
        }
    }

    private func applyZip(_ data: Data, to folder: URL, fixID: String, appID: Int) throws -> (modified: Int, added: Int) {
        let extracted = try extractZip(data)
        defer { extracted.cleanup() }
        let rootPath = extracted.root.standardizedFileURL.path
        var planned: [(relative: String, source: URL, dest: URL, existed: Bool)] = []
        if let walker = fm.enumerator(at: extracted.root, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey], options: [.skipsHiddenFiles]) {
            for case let file as URL in walker {
                let values = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                if values.isSymbolicLink == true || isSymlink(file) { continue }
                guard values.isRegularFile == true else { continue }
                let path = file.standardizedFileURL.path
                guard path.hasPrefix(rootPath + "/") else { continue }
                let rawRel = String(path.dropFirst(rootPath.count + 1))
                guard let rel = safeRelativePath(rawRel) else { continue }
                let dest = destination(in: folder, relative: rel)
                let destPath = dest.standardizedFileURL.path
                guard destPath.hasPrefix(folder.standardizedFileURL.path + "/") else { continue }
                var isDir: ObjCBool = false
                if fm.fileExists(atPath: dest.path, isDirectory: &isDir), isDir.boolValue { continue }
                if isSymlink(dest) { continue }
                planned.append((rel, file, dest, fm.fileExists(atPath: dest.path)))
            }
        }
        guard !planned.isEmpty else {
            throw LuaingError.message("The fix zip contained no safe files to apply.")
        }
        let fixKey = safeFixKey(fixID)
        let recDir = recordDir(folder)
        let backupsRoot = recDir.appendingPathComponent("backups", isDirectory: true).appendingPathComponent(fixKey, isDirectory: true)
        try fm.createDirectory(at: backupsRoot, withIntermediateDirectories: true)
        let provisional = LuaingFixRecord(appId: appID, fixId: fixID,
                                          appliedAt: ISO8601DateFormatter().string(from: Date()),
                                          files: planned.map { entry in
            LuaingFixRecord.Entry(relativePath: entry.relative, action: entry.existed ? "modified" : "added",
                                  backupPath: entry.existed ? "backups/\(fixKey)/\(entry.relative)" : nil,
                                  hashAfter: nil, hashBefore: nil)
        })
        try writeRecord(provisional, folder: folder)

        var applied: [(dest: URL, backup: URL?, existed: Bool)] = []
        var records: [LuaingFixRecord.Entry] = []
        do {
            for entry in planned {
                let newData = try Data(contentsOf: entry.source)
                let backupRel = entry.existed ? "backups/\(fixKey)/\(entry.relative)" : nil
                let backupURL = backupRel.map { recDir.appendingPathComponent($0) }
                var beforeHash: String?
                if entry.existed, let backupURL {
                    let oldData = try Data(contentsOf: entry.dest)
                    beforeHash = hash(oldData)
                    try fm.createDirectory(at: backupURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try oldData.write(to: backupURL, options: .atomic)
                }
                try fm.createDirectory(at: entry.dest.deletingLastPathComponent(), withIntermediateDirectories: true)
                try newData.write(to: entry.dest, options: .atomic)
                let afterHash = hash(newData)
                applied.append((entry.dest, backupURL, entry.existed))
                records.append(LuaingFixRecord.Entry(relativePath: entry.relative,
                                                     action: entry.existed ? "modified" : "added",
                                                     backupPath: backupRel,
                                                     hashAfter: afterHash,
                                                     hashBefore: beforeHash))
            }
            let final = LuaingFixRecord(appId: appID, fixId: fixID,
                                        appliedAt: ISO8601DateFormatter().string(from: Date()),
                                        files: records)
            try writeRecord(final, folder: folder)
            let modified = records.filter { $0.action == "modified" }.count
            return (modified, records.count - modified)
        } catch {
            for item in applied.reversed() {
                if item.existed, let backup = item.backup, let old = try? Data(contentsOf: backup) {
                    try? old.write(to: item.dest, options: .atomic)
                } else if !item.existed {
                    try? fm.removeItem(at: item.dest)
                }
            }
            try? fm.removeItem(at: recordURL(folder, fixID: fixID))
            try? fm.removeItem(at: backupsRoot)
            throw error
        }
    }

    func revertFix(game: LuaingFixGame, fix: LuaingFixItem) async {
        guard !isBusy(fix.id, slot: "revert") else { return }
        setBusy(fix.id, slot: "revert", true)
        statusMessage = ""
        statusError = ""
        defer { setBusy(fix.id, slot: "revert", false) }
        do {
            guard let folder = gameFolder(appID: game.appID) else {
                throw LuaingError.message("Game folder not found.")
            }
            if let current = LibraryModel.shared.activeEntry, current.steamAppID == game.appID {
                throw LuaingError.message("Quit \(game.name) before reverting the fix.")
            }
            guard let record = readRecord(folder, fixID: fix.id) else {
                throw LuaingError.message("No record of this fix being applied.")
            }
            let recDir = recordDir(folder)
            for entry in record.files {
                guard let rel = safeRelativePath(entry.relativePath) else { continue }
                let dest = destination(in: folder, relative: rel)
                if fm.fileExists(atPath: dest.path), let after = entry.hashAfter, !after.isEmpty {
                    let currentData = try Data(contentsOf: dest)
                    guard hash(currentData) == after else {
                        throw LuaingError.message("A file was changed after this fix was applied (\(rel)); revert stopped safely.")
                    }
                }
            }
            for entry in record.files.reversed() {
                guard let rel = safeRelativePath(entry.relativePath) else { continue }
                let dest = destination(in: folder, relative: rel)
                if entry.action == "modified" {
                    guard let backupRel = entry.backupPath else { continue }
                    let backup = recDir.appendingPathComponent(backupRel)
                    guard fm.fileExists(atPath: backup.path) else {
                        throw LuaingError.message("Backup missing for \(rel); cannot revert safely.")
                    }
                    let old = try Data(contentsOf: backup)
                    try fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try old.write(to: dest, options: .atomic)
                } else if entry.action == "added" {
                    if fm.fileExists(atPath: dest.path) { try fm.removeItem(at: dest) }
                }
            }
            let fixKey = safeFixKey(fix.id)
            try? fm.removeItem(at: recordURL(folder, fixID: fix.id))
            try? fm.removeItem(at: recDir.appendingPathComponent("backups", isDirectory: true).appendingPathComponent(fixKey, isDirectory: true))
            refreshApplied(appID: game.appID)
            statusMessage = "Fix reverted for \(game.name)."
        } catch {
            statusError = error.localizedDescription
        }
    }
}
