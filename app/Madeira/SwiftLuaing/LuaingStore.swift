// SPDX-License-Identifier: GPL-3.0-or-later
// Fork-only Luaing state: Discord/LuaTools login, Steam search and the two
// install paths (native Madeira DepotDownloader or Wine Steam + BetterSteamTools).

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

    private var searchTask: Task<Void, Never>?
    private var started = false

    private init() {}

    func start() async {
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
        await LuaingClient.sources(appID: appID)
    }

    func hasActiveJob(for appID: Int) -> Bool {
        jobs.contains { job in
            guard job.appID == appID else { return false }
            switch job.state {
            case .preparing, .downloading: return true
            case .done, .failed: return false
            }
        }
    }

    private func setMessage(_ id: UUID, _ message: String, state: LuaingJob.State? = nil) {
        guard let index = jobs.firstIndex(where: { $0.id == id }) else { return }
        jobs[index].message = message
        if let state { jobs[index].state = state }
    }

    private func setProgress(_ id: UUID, _ progress: SteamDownloadProgress) {
        guard let index = jobs.firstIndex(where: { $0.id == id }) else { return }
        jobs[index].progress = progress
    }

    /// Install one game. Both paths share search/auth/manifest fetching:
    /// - `.steamUnlocker`: writes LuaTools .lua + manifests and BetterSteamTools
    ///   into the Wine Steam folder; Steam does the unlock and download.
    /// - `.native`: parses depot keys/manifests and downloads them with
    ///   Madeira's DepotDownloader into the managed Steam library.
    func install(game: LuaingSearchResult, source: String, mode: LuaingMode) async {
        guard !hasActiveJob(for: game.id) else {
            errorMessage = "This game is already being added."
            return
        }
        errorMessage = ""
        var job = LuaingJob(appID: game.id, title: game.name, mode: mode)
        job.message = "Starting…"
        jobs.insert(job, at: 0)
        let jobID = job.id

        do {
            let session = try await LuaingClient.validSession()
            signedIn = true
            accountEmail = session.email

            setMessage(jobID, "Downloading LuaTools manifest…")
            let pack = try await LuaingClient.downloadLuaPack(appID: game.id, source: source,
                                                               gameName: game.name, token: session.accessToken)
            let lua = LuaingLuaFile.parse(pack.luaText, fallbackAppID: UInt32(game.id))

            switch mode {
            case .steamUnlocker:
                setMessage(jobID, "Installing BetterSteamTools…")
                try await LuaingClient.installBetterSteamTools { [weak self] message in
                    Task { @MainActor [weak self] in self?.setMessage(jobID, message) }
                }
                setMessage(jobID, "Installing LuaTools files into Wine Steam…")
                var manifests = pack.manifestFiles
                if let lua {
                    for depot in lua.depots {
                        if pack.manifestData(depotID: depot.depotID, manifestID: depot.manifestID) != nil { continue }
                        if let data = try? await LuaingClient.fetchManifest(depotID: depot.depotID,
                                                                           manifestID: depot.manifestID,
                                                                           token: session.accessToken) {
                            manifests["\(depot.depotID)_\(depot.manifestID).manifest"] = data
                        }
                    }
                }
                try LuaingClient.writeLuaFiles(pack: pack, appID: game.id, manifests: manifests)
                setMessage(jobID, "Installed into Wine Steam. Close and reopen Steam to load \(game.name).", state: .done)

            case .native:
                guard SteamOwnedLibrary.shared.signedIn else { throw LuaingError.steamNotSignedIn }
                guard let lua else { throw LuaingError.message("Could not parse the LuaTools .lua file.") }
                guard !lua.depots.isEmpty else {
                    throw LuaingError.message("No Windows depot keys were found in the LuaTools .lua file.")
                }
                var keys: [UInt32: Data] = [:]
                var rawManifests: [UInt32: Data] = [:]
                var manifestFiles: [String: Data] = [:]
                for depot in lua.depots {
                    guard let key = depot.key else {
                        throw LuaingError.message("Depot \(depot.depotID) has an invalid key.")
                    }
                    keys[depot.depotID] = key
                    let data: Data
                    if let bundled = pack.manifestData(depotID: depot.depotID, manifestID: depot.manifestID) {
                        data = bundled
                    } else {
                        setMessage(jobID, "Fetching manifest \(depot.depotID)…")
                        data = try await LuaingClient.fetchManifest(depotID: depot.depotID,
                                                                     manifestID: depot.manifestID,
                                                                     token: session.accessToken)
                    }
                    rawManifests[depot.depotID] = data
                    manifestFiles["\(depot.depotID)_\(depot.manifestID).manifest"] = data
                }
                try? LuaingClient.writeLuaFiles(pack: pack, appID: game.id, manifests: manifestFiles)
                let safeName = SteamInstallFiles.safeFolderName(game.name.isEmpty ? "app_\(game.id)" : game.name)
                let installDir = safeName.isEmpty ? "app_\(game.id)" : safeName
                let info = lua.steamAppInfo(name: game.name, installDir: installDir)
                setMessage(jobID, "Downloading depots with Madeira…", state: .downloading)
                let folder = try await SteamOwnedLibrary.shared.installLua(info, keys: keys, manifests: rawManifests) { [weak self] progress in
                    Task { @MainActor [weak self] in self?.setProgress(jobID, progress) }
                }
                setMessage(jobID, "Installed in \(folder.lastPathComponent) and added to the Steam library.", state: .done)
            }
        } catch {
            setMessage(jobID, error.localizedDescription, state: .failed(error.localizedDescription))
            errorMessage = error.localizedDescription
        }
    }
}
