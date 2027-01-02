// SPDX-License-Identifier: GPL-3.0-or-later
// Fork-only Luaing tab: search Steam, sign in to LuaTools, add a game to the
// Steam library as not installed, then download it from Stores -> Steam like
// any other Steam game.

import SwiftUI
import UIKit
import SafariServices
import Darwin

struct LuaingRootView: View {
    @ObservedObject private var store = LuaingStore.shared
    @ObservedObject private var steam = SteamOwnedLibrary.shared
    @ObservedObject private var autofix = AutofixCenter.shared
    @State private var selectedGame: LuaingSearchResult?
    @State private var code = ""
    @State private var showSettings = false
    @State private var showFixes = false
    @State private var showAutofix = false

    var body: some View {
        NewLookScrollPage(refresh: { await store.searchNow(); await store.refreshAddedGames(force: true) }) { _ in
            VStack(alignment: .leading, spacing: 16) {
                if store.signedIn {
                    signedInRow
                } else {
                    signInCard
                }
                autofixCard
                if store.signedIn && !store.addedIDs.isEmpty {
                    HStack(spacing: 8) {
                        Button {
                            Task { await store.refreshAddedGames(force: true) }
                        } label: {
                            Label("Check for updates", systemImage: "arrow.clockwise")
                                .font(.caption.weight(.semibold))
                        }
                        .buttonStyle(.bordered)
                        .disabled(store.checkingUpdates)
                        if store.checkingUpdates { ProgressView() }
                        Spacer(minLength: 0)
                    }
                }
                if !store.updateStatus.isEmpty {
                    Text(store.updateStatus)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if !store.errorMessage.isEmpty {
                    Text(store.errorMessage)
                        .font(.caption)
                        .foregroundStyle(.red)
                }
                if store.searching {
                    HStack(spacing: 8) {
                        ProgressView()
                        Text("Searching Steam…").font(.subheadline).foregroundStyle(.secondary)
                    }
                }
                if !store.searchError.isEmpty {
                    Text(store.searchError).font(.caption).foregroundStyle(.red)
                }
                if trimmedQuery.isEmpty {
                    if store.addedGames.isEmpty {
                        emptyIntro
                    } else {
                        addedGamesSection
                    }
                } else if store.results.isEmpty && !store.searching {
                    ContentUnavailableView.search(text: store.query)
                } else if !store.results.isEmpty {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 155), spacing: 14)], alignment: .leading, spacing: 16) {
                        ForEach(store.results) { game in
                            Button { selectedGame = game } label: {
                                LuaingGameCard(game: game, added: store.isAdded(game.id))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                if !store.jobs.isEmpty {
                    jobsSection
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .searchable(text: $store.query, placement: .navigationBarDrawer(displayMode: .always), prompt: Text("Search Steam games"))
        .autocorrectionDisabled()
        .textInputAutocapitalization(.never)
        .onChange(of: store.query) { _, _ in store.scheduleSearch() }
        .sheet(item: $selectedGame) { game in
            LuaingGameSheet(game: game)
        }
        .onChange(of: selectedGame) { _, game in
            if game == nil { store.refreshAdded() }
        }
        .onChange(of: showFixes) { _, showing in
            if !showing { store.refreshAdded() }
        }
        .sheet(isPresented: $showSettings) {
            LuaingSettingsSheet()
        }
        .sheet(isPresented: $showFixes) {
            LuaingFixesView()
        }
        .sheet(isPresented: $showAutofix) {
            AutofixSettingsSheet()
        }
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                Button { showFixes = true } label: {
                    Image(systemName: "wrench.and.screwdriver")
                }
                .accessibilityLabel("Luaing Fixes")
                Button { showAutofix = true } label: {
                    Image(systemName: "wand.and.stars")
                }
                .accessibilityLabel("Autofix")
                Button { showSettings = true } label: {
                    Image(systemName: "gearshape")
                }
                .accessibilityLabel("Luaing Settings")
            }
        }
        .task { await store.start(); await store.refreshAddedGames() }
        .onAppear { store.refreshAdded() }
    }

    private var trimmedQuery: String {
        store.query.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var autofixCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "wand.and.stars")
                    .foregroundStyle(.purple)
                    .font(.title3)
                VStack(alignment: .leading, spacing: 3) {
                    Text("Autofix").font(.headline)
                    Text(autofix.statusText)
                        .font(.caption)
                        .foregroundStyle(autofix.lastError == nil ? Color.secondary : Color.red)
                        .lineLimit(2)
                }
                Spacer(minLength: 0)
            }
            HStack(spacing: 8) {
                Button("Open Autofix") { showAutofix = true }
                    .font(.caption.weight(.semibold))
                    .buttonStyle(.bordered)
                if autofix.enabled {
                    Button(role: .destructive) {
                        autofix.stopAutofix()
                    } label: {
                        Label("Stop Autofix", systemImage: "stop.circle")
                            .font(.caption.weight(.semibold))
                    }
                    .buttonStyle(.bordered)
                }
                Spacer(minLength: 0)
            }
        }
        .padding(12)
        .background(Color(uiColor: .secondarySystemFill), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private var emptyIntro: some View {
        VStack(alignment: .leading, spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.largeTitle)
                .foregroundStyle(.secondary)
            Text("Luaing").font(.title3.weight(.semibold))
            Text("Search a Steam game and add it to your library. It appears under Stores → Steam as not installed; tap Download there to download it with Madeira like any other Steam game.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
        .padding(.vertical, 24)
    }

    private var addedGamesSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Your Luaing games").font(.headline)
            Text("\(store.addedGames.count) game\(store.addedGames.count == 1 ? "" : "s") with LuaTools depot keys and manifests. Tap a game to open it.")
                .font(.caption)
                .foregroundStyle(.secondary)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 155), spacing: 14)], alignment: .leading, spacing: 16) {
                ForEach(store.addedGames) { added in
                    Button {
                        selectedGame = LuaingSearchResult(id: Int(added.appID), name: added.name, iconURL: nil, coverURL: nil)
                    } label: {
                        LuaingGameCard(game: LuaingSearchResult(id: Int(added.appID), name: added.name, iconURL: nil, coverURL: nil), added: true)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private var signInCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Sign in to LuaTools").font(.headline)
            Text("Join the LuaTools Discord, run /login in #bot-spam, and paste the 6-character code here. The code is single-use and expires in about 5 minutes.")
                .font(.caption)
                .foregroundStyle(.secondary)
            HStack(spacing: 8) {
                TextField("Code", text: $code)
                    .textFieldStyle(.roundedBorder)
                    .textInputAutocapitalization(.characters)
                    .autocorrectionDisabled()
                    .font(.system(.body, design: .monospaced))
                Button(store.authBusy ? "Signing in…" : "Sign In") {
                    Task {
                        await store.signIn(code: code)
                        if store.signedIn { code = "" }
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(store.authBusy || code.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            if !store.authError.isEmpty {
                Text(store.authError).font(.caption).foregroundStyle(.red)
            }
        }
        .padding(14)
        .background(Color(uiColor: .secondarySystemFill), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private var signedInRow: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "checkmark.seal.fill")
                .foregroundStyle(.green)
                .font(.title3)
            VStack(alignment: .leading, spacing: 4) {
                Text(store.accountEmail ?? "LuaTools account").font(.subheadline.weight(.semibold))
                Text(steam.signedIn ? "Steam signed in · added games show under Stores → Steam" : "Steam not signed in · sign in under Settings › Steam to download")
                    .font(.caption)
                    .foregroundStyle(steam.signedIn ? Color.secondary : Color.orange)
            }
            Spacer(minLength: 0)
            Button("Sign Out") { store.signOut() }
                .font(.caption)
                .buttonStyle(.bordered)
        }
        .padding(12)
        .background(Color(uiColor: .secondarySystemFill), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private var jobsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Recent").font(.headline)
            ForEach(store.jobs) { job in
                LuaingJobRow(job: job)
            }
        }
        .padding(.top, 4)
    }
}

struct LuaingCoverImage: View {
    let url: URL?

    var body: some View {
        ZStack {
            Color(uiColor: .secondarySystemFill)
            if let url {
                AsyncImage(url: url) { image in
                    image.resizable().scaledToFill()
                } placeholder: {
                    Image(systemName: "gamecontroller.fill")
                        .font(.title2)
                        .foregroundStyle(.tertiary)
                }
            } else {
                Image(systemName: "gamecontroller.fill")
                    .font(.title2)
                    .foregroundStyle(.tertiary)
            }
        }
        .aspectRatio(3.0 / 4.0, contentMode: .fit)
        .frame(maxWidth: .infinity)
        .clipped()
        .accessibilityHidden(true)
    }
}

struct LuaingGameCard: View {
    let game: LuaingSearchResult
    let added: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            LuaingCoverImage(url: game.coverURL ?? game.steamCover)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(alignment: .topTrailing) {
                    if added {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.title3)
                            .symbolRenderingMode(.palette)
                            .foregroundStyle(.white, .green)
                            .padding(6)
                    }
                }
            Text(game.name)
                .font(.subheadline.weight(.semibold))
                .lineLimit(2)
                .multilineTextAlignment(.leading)
                .foregroundStyle(.primary)
            Text(added ? "In Library" : "App \(game.id)")
                .font(.caption2)
                .foregroundStyle(added ? Color.green : Color.secondary)
        }
    }
}

struct LuaingJobRow: View {
    let job: LuaingJob

    private var color: Color {
        switch job.state {
        case .preparing: return .secondary
        case .done: return .green
        case .failed: return .red
        }
    }

    private var isActive: Bool {
        if case .preparing = job.state { return true }
        return false
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(job.title).font(.subheadline.weight(.semibold)).lineLimit(1)
                Spacer(minLength: 0)
                Image(systemName: isActive ? "clock" : (job.state == .done ? "checkmark.circle.fill" : "exclamationmark.triangle.fill"))
                    .foregroundStyle(color)
            }
            Text(job.message.isEmpty ? "Preparing…" : job.message)
                .font(.caption)
                .foregroundStyle(color)
                .lineLimit(4)
            if isActive {
                ProgressView()
            }
        }
        .padding(12)
        .background(Color(uiColor: .secondarySystemFill), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}

struct LuaingGameSheet: View {
    let game: LuaingSearchResult
    @ObservedObject private var store = LuaingStore.shared
    @ObservedObject private var steam = SteamOwnedLibrary.shared
    @ObservedObject private var games = SteamGamesModel.shared
    @Environment(\.dismiss) private var dismiss
    @State private var sources: [String] = ["Auto"]
    @State private var source = UserDefaults.standard.string(forKey: "madeira.luaing.source") ?? "Auto"
    @State private var loadingSources = false

    private var latestJob: LuaingJob? {
        store.jobs.first { $0.appID == game.id }
    }
    private var active: Bool { store.hasActiveJob(for: game.id) }
    private var added: Bool { store.isAdded(game.id) }
    private var installed: Bool { games.games.contains { $0.id == game.id } }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    HStack(alignment: .top, spacing: 12) {
                        LuaingCoverImage(url: game.coverURL ?? game.steamCover)
                            .frame(width: 96, height: 128)
                            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                        VStack(alignment: .leading, spacing: 6) {
                            Text(game.name).font(.title3.weight(.semibold)).lineLimit(4)
                            Text("Steam App \(game.id)").font(.caption).foregroundStyle(.secondary)
                            if loadingSources {
                                HStack(spacing: 6) { ProgressView(); Text("Loading sources…").font(.caption).foregroundStyle(.secondary) }
                            }
                        }
                    }

                    sourceSection

                    Button {
                        Task { await store.addToLibrary(game: game, preferredSource: source) }
                    } label: {
                        VStack(alignment: .leading, spacing: 3) {
                            Label(installed ? "Installed" : (added ? "In Library" : "Add to Library"),
                                  systemImage: installed ? "checkmark.seal.fill" : (added ? "checkmark.circle.fill" : "plus.circle"))
                                .font(.subheadline.weight(.semibold))
                            Text(installed
                                 ? "Already installed. Open it from your Library or Stores → Steam."
                                 : (added
                                    ? "Available under Stores → Steam as not installed. Tap Download there to install it with Madeira."
                                    : "Fetch LuaTools keys and manifests and add the game as not installed. Download it later from Stores → Steam."))
                                .font(.caption2)
                                .multilineTextAlignment(.leading)
                                .foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(active || added || installed || !store.signedIn)

                    if added && !installed {
                        Button(role: .destructive) {
                            store.removeFromLibrary(appID: game.id)
                            dismiss()
                        } label: {
                            Label("Remove from Luaing library", systemImage: "trash")
                        }
                        .buttonStyle(.bordered)
                        .disabled(active)
                    }

                    if let job = latestJob {
                        LuaingJobRow(job: job)
                    }
                    if !store.errorMessage.isEmpty {
                        Text(store.errorMessage).font(.caption).foregroundStyle(.red)
                    }
                    if !store.signedIn {
                        Text("Sign in to LuaTools at the top of the Luaing tab first.")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                    if !steam.signedIn {
                        Text("Sign in to Steam in Settings › Steam to download added games from Stores → Steam.")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                }
                .padding(16)
            }
            .navigationTitle("Add to Library")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                }
            }
        }
        .task { await loadSources() }
    }

    @ViewBuilder private var sourceSection: some View {
        if sources.count > 1 {
            VStack(alignment: .leading, spacing: 6) {
                Text("Manifest source").font(.caption).foregroundStyle(.secondary)
                Picker("Manifest source", selection: $source) {
                    ForEach(sources, id: \.self) { name in
                        Text(name == "Auto" ? "Auto (fallback)" : name).tag(name)
                    }
                }
                .pickerStyle(.menu)
                .onChange(of: source) { _, newValue in
                    UserDefaults.standard.set(newValue, forKey: "madeira.luaing.source")
                }
            }
        } else {
            HStack(spacing: 6) {
                Text("Source").font(.caption).foregroundStyle(.secondary)
                Text(source == "Auto" ? "Auto (fallback)" : source).font(.subheadline.weight(.medium))
            }
        }
    }

    private func loadSources() async {
        loadingSources = true
        let found = await store.sources(for: game.id)
        var names = ["Auto"]
        for name in found where !names.contains(where: { $0.caseInsensitiveCompare(name) == .orderedSame }) {
            names.append(name)
        }
        sources = names
        if !names.contains(where: { $0.caseInsensitiveCompare(source) == .orderedSame }) {
            source = "Auto"
        }
        loadingSources = false
    }
}

struct LuaingSettingsSheet: View {
    @ObservedObject private var store = LuaingStore.shared
    @Environment(\.dismiss) private var dismiss
    @State private var hubcapKey = ""
    @State private var luaCloudKey = ""
    @State private var cloudBusy = false
    @State private var cloudEnabled = false
    @State private var cloudMessage = ""
    @State private var cloudError = ""
    @State private var googleConnected = false
    @State private var googleMessage = ""
    @State private var googleError = ""
    @State private var googleAuthURL: URL?
    @State private var googleAuthServer: LuaingGoogleAuthServer?

    var body: some View {
        NavigationStack {
            Form {
                Section("Manifest sources") {
                    SecureField("Hubcap API key", text: $hubcapKey)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Button("Save Hubcap key") {
                        store.saveHubcapKey(hubcapKey)
                        cloudMessage = hubcapKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                            ? "Hubcap key cleared." : "Hubcap key saved."
                    }
                    .disabled(hubcapKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    Button("Clear Hubcap key", role: .destructive) {
                        store.saveHubcapKey("")
                        hubcapKey = ""
                        cloudMessage = "Hubcap key cleared."
                    }
                    Text("Auto tries a configured Hubcap key first, then Luie, Ryuu, TwentyTwo Cloud, Sushi and Skyflare. A picked source is tried first, with fallback.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Section("Google Drive cloud saves (free)") {
                    Text(googleConnected ? "Google Drive connected" : "Google Drive not connected")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(googleConnected ? Color.green : Color.secondary)
                    Button(cloudBusy ? "Working…" : "Connect Google Drive") {
                        Task { await connectGoogleDrive() }
                    }
                    .disabled(cloudBusy)
                    if googleConnected {
                        Button("Enable Google Drive saves") {
                            Task { await enableSavedGoogleDrive() }
                        }
                        .disabled(cloudBusy)
                        Button("Disconnect Google Drive", role: .destructive) {
                            store.disconnectGoogleDrive()
                            googleConnected = store.googleDriveConnected()
                            googleMessage = store.updateStatus
                        }
                    }
                    if cloudEnabled {
                        Button("Disable CloudRedirect", role: .destructive) {
                            do {
                                try store.disableCloudSaves()
                                cloudEnabled = store.cloudRedirectEnabled()
                                googleMessage = store.updateStatus
                            } catch {
                                googleError = error.localizedDescription
                            }
                        }
                    }
                    Text("Free cloud saves through CloudRedirect + BetterSteamTools. Sign in with Google and CloudRedirect stores saves in your Drive. Restart Steam after enabling or disabling.")
                        .font(.caption).foregroundStyle(.secondary)
                    if !googleMessage.isEmpty {
                        Text(googleMessage).font(.caption).foregroundStyle(.secondary)
                    }
                    if !googleError.isEmpty {
                        Text(googleError).font(.caption).foregroundStyle(.red)
                    }
                }
                Section("LuaCloud cloud saves (paid)") {
                    Text(cloudEnabled ? "CloudRedirect enabled" : "CloudRedirect not enabled")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(cloudEnabled ? Color.green : Color.secondary)
                    SecureField("LuaCloud key (lc_…)", text: $luaCloudKey)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Button("Fetch key from LuaTools account") {
                        Task { await fetchLuaCloudKey() }
                    }
                    .disabled(cloudBusy || !store.signedIn)
                    Button(cloudBusy ? "Working…" : "Enable LuaCloud saves") {
                        Task { await enableCloudSaves() }
                    }
                    .disabled(cloudBusy)
                    if cloudEnabled {
                        Button("Disable CloudRedirect", role: .destructive) {
                            do {
                                try store.disableCloudSaves()
                                cloudEnabled = store.cloudRedirectEnabled()
                                cloudMessage = store.updateStatus
                            } catch {
                                cloudError = error.localizedDescription
                            }
                        }
                    }
                    Text("Installs BetterSteamTools + cloud_redirect.dll into Wine Steam and points CloudRedirect at LuaCloud. Restart Steam after enabling or disabling.")
                        .font(.caption).foregroundStyle(.secondary)
                    if !cloudMessage.isEmpty {
                        Text(cloudMessage).font(.caption).foregroundStyle(.secondary)
                    }
                    if !cloudError.isEmpty {
                        Text(cloudError).font(.caption).foregroundStyle(.red)
                    }
                }
            }
            .navigationTitle("Luaing Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                }
            }
            .onAppear {
                hubcapKey = store.hubcapKey()
                luaCloudKey = store.luaCloudKey()
                cloudEnabled = store.cloudRedirectEnabled()
                googleConnected = store.googleDriveConnected()
            }
            .sheet(isPresented: Binding(
                get: { googleAuthURL != nil },
                set: { shown in
                    if !shown {
                        googleAuthURL = nil
                        googleAuthServer?.cancel()
                    }
                }
            ), onDismiss: {
                googleAuthServer?.cancel()
            }) {
                if let url = googleAuthURL {
                    LuaingSafariView(url: url)
                        .ignoresSafeArea()
                }
            }
        }
    }

    private func connectGoogleDrive() async {
        cloudBusy = true
        googleError = ""
        googleMessage = ""
        defer { cloudBusy = false }
        do {
            let server = try LuaingGoogleAuthServer()
            googleAuthServer = server
            googleAuthURL = server.authURL
            let code = try await server.waitForCode()
            googleAuthURL = nil
            googleAuthServer = nil
            let tokens = try await LuaingClient.exchangeGoogleCode(code: code,
                                                                   redirectURI: server.redirectURI,
                                                                   verifier: server.verifier)
            try await store.enableGoogleDriveSaves(tokens)
            googleConnected = store.googleDriveConnected()
            cloudEnabled = store.cloudRedirectEnabled()
            googleMessage = store.updateStatus
        } catch {
            googleAuthURL = nil
            googleAuthServer = nil
            googleError = error.localizedDescription
        }
    }

    private func enableSavedGoogleDrive() async {
        cloudBusy = true
        googleError = ""
        defer { cloudBusy = false }
        do {
            try await store.enableSavedGoogleDriveSaves()
            googleConnected = store.googleDriveConnected()
            cloudEnabled = store.cloudRedirectEnabled()
            googleMessage = store.updateStatus
        } catch {
            googleError = error.localizedDescription
        }
    }

    private func fetchLuaCloudKey() async {
        cloudBusy = true
        cloudError = ""
        defer { cloudBusy = false }
        do {
            luaCloudKey = try await store.fetchLuaCloudKey()
            cloudMessage = "LuaCloud key saved."
        } catch {
            cloudError = error.localizedDescription
        }
    }

    private func enableCloudSaves() async {
        cloudBusy = true
        cloudError = ""
        defer { cloudBusy = false }
        do {
            var key = luaCloudKey.trimmingCharacters(in: .whitespacesAndNewlines)
            if key.isEmpty {
                key = try await store.fetchLuaCloudKey()
                luaCloudKey = key
            }
            try await store.enableCloudSaves(luaCloudKey: key)
            cloudEnabled = store.cloudRedirectEnabled()
            cloudMessage = store.updateStatus
        } catch {
            cloudError = error.localizedDescription
        }
    }
}

// MARK: - Luaing Fixes (Denuvo / online-fix)

struct LuaingFixesView: View {
    @ObservedObject private var store = LuaingFixesStore.shared
    @ObservedObject private var luaing = LuaingStore.shared
    @ObservedObject private var steamGames = SteamGamesModel.shared
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var myGamesOnly = true
    @State private var selectedTagID: String?
    @State private var selectedGame: LuaingFixGame?
    @State private var didDefault = false

    private var myIDs: Set<Int> {
        luaing.addedIDs.union(Set(steamGames.games.filter { $0.installed }.map(\.id)))
    }

    private var filtered: [LuaingFixGame] {
        var list = store.games
        if myGamesOnly { list = list.filter { myIDs.contains($0.appID) } }
        if let tag = selectedTagID { list = list.filter { $0.tagIDs.contains(tag) } }
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.isEmpty {
            list = list.filter {
                $0.name.localizedCaseInsensitiveContains(text) || $0.appid.contains(text)
            }
        }
        return list
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 8) {
                        Button {
                            myGamesOnly.toggle()
                        } label: {
                            Label("My games", systemImage: myGamesOnly ? "checkmark.circle.fill" : "circle")
                                .font(.caption.weight(.semibold))
                        }
                        .buttonStyle(.bordered)
                        .tint(myGamesOnly ? Color.accentColor : Color.secondary)
                        Spacer(minLength: 0)
                        Text("\(filtered.count) games")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            Button("All tags") { selectedTagID = nil }
                                .font(.caption2.weight(.semibold))
                                .buttonStyle(.bordered)
                                .tint(selectedTagID == nil ? Color.accentColor : Color.secondary)
                            ForEach(store.tags) { tag in
                                Button(tag.name) {
                                    selectedTagID = selectedTagID == tag.id ? nil : tag.id
                                }
                                .font(.caption2.weight(.semibold))
                                .buttonStyle(.bordered)
                                .tint(selectedTagID == tag.id ? Color.accentColor : Color.secondary)
                            }
                        }
                    }
                    if store.loading && store.games.isEmpty {
                        HStack(spacing: 8) { ProgressView(); Text("Loading fixes…").foregroundStyle(.secondary) }
                            .frame(maxWidth: .infinity, alignment: .center)
                            .padding(.vertical, 30)
                    } else if !store.error.isEmpty {
                        Text(store.error).font(.caption).foregroundStyle(.red)
                    } else if filtered.isEmpty {
                        ContentUnavailableView {
                            Label("No fixes found", systemImage: "wrench.and.screwdriver")
                        } description: {
                            Text(myGamesOnly ? "Add or install a game, or turn off My games to browse all fixes." : "Try a different search or tag.")
                        }
                        .padding(.top, 24)
                    } else {
                        LazyVStack(spacing: 8) {
                            ForEach(filtered) { game in
                                Button { selectedGame = game } label: {
                                    LuaingFixGameCard(game: game, inMyGames: myIDs.contains(game.appID))
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }
                .padding(14)
            }
            .navigationTitle("Luaing Fixes")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: Text("Search games or App ID"))
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        Task { await store.load(force: true) }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .disabled(store.loading)
                }
            }
            .task {
                if !didDefault {
                    didDefault = true
                    if myIDs.isEmpty { myGamesOnly = false }
                }
                await store.load()
            }
            .sheet(item: $selectedGame) { game in
                LuaingGameFixesSheet(game: game)
            }
        }
    }
}

struct LuaingFixGameCard: View {
    let game: LuaingFixGame
    let inMyGames: Bool

    var body: some View {
        HStack(spacing: 11) {
            ZStack {
                Color(uiColor: .secondarySystemFill)
                if let url = game.coverURL {
                    AsyncImage(url: url) { image in
                        image.resizable().scaledToFill()
                    } placeholder: {
                        Image(systemName: "wrench.and.screwdriver.fill")
                            .foregroundStyle(.tertiary)
                    }
                } else {
                    Image(systemName: "wrench.and.screwdriver.fill")
                        .foregroundStyle(.tertiary)
                }
            }
            .frame(width: 92, height: 52)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            VStack(alignment: .leading, spacing: 3) {
                Text(game.name)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                    .foregroundStyle(.primary)
                HStack(spacing: 5) {
                    Text(game.fixCount == 1 ? "1 fix" : "\(game.fixCount) fixes")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.secondary)
                    if inMyGames {
                        Text("My game")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.green)
                    }
                }
                if let first = game.tags?.first {
                    Text(first.name)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 0)
            Image(systemName: "chevron.right")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.tertiary)
        }
        .padding(9)
        .background(Color(uiColor: .secondarySystemGroupedBackground),
                    in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}

struct LuaingGameFixesSheet: View {
    let game: LuaingFixGame
    @ObservedObject private var store = LuaingFixesStore.shared
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    HStack(spacing: 11) {
                        ZStack {
                            Color(uiColor: .secondarySystemFill)
                            if let url = game.coverURL {
                                AsyncImage(url: url) { image in
                                    image.resizable().scaledToFill()
                                } placeholder: {
                                    Image(systemName: "wrench.and.screwdriver.fill").foregroundStyle(.tertiary)
                                }
                            }
                        }
                        .frame(width: 104, height: 58)
                        .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                        VStack(alignment: .leading, spacing: 3) {
                            Text(game.name).font(.headline).lineLimit(2)
                            Text(store.isInstalled(appID: game.appID) ? "Installed · fixes can be applied" : "Not installed · manifest fixes only")
                                .font(.caption)
                                .foregroundStyle(store.isInstalled(appID: game.appID) ? Color.green : Color.secondary)
                        }
                        Spacer(minLength: 0)
                    }
                    if !store.statusMessage.isEmpty {
                        Text(store.statusMessage)
                            .font(.caption)
                            .foregroundStyle(.green)
                    }
                    if !store.statusError.isEmpty {
                        Text(store.statusError)
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                    if store.loadingFixes {
                        HStack(spacing: 8) { ProgressView(); Text("Loading fixes…").foregroundStyle(.secondary) }
                    } else if store.fixes.isEmpty {
                        Text("No fixes listed for this game.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(store.fixes) { fix in
                            LuaingFixRow(game: game, fix: fix)
                        }
                    }
                }
                .padding(14)
            }
            .navigationTitle("Fixes")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                }
            }
        }
        .task { await store.open(game) }
    }
}

struct LuaingFixRow: View {
    let game: LuaingFixGame
    let fix: LuaingFixItem
    @ObservedObject private var store = LuaingFixesStore.shared

    private var installed: Bool { store.isInstalled(appID: game.appID) }
    private var anyBusy: Bool {
        store.isBusy(fix.id, slot: "manifest") || store.isBusy(fix.id, slot: "fix") || store.isBusy(fix.id, slot: "revert")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(fix.title).font(.subheadline.weight(.semibold))
            if let desc = fix.description, !desc.isEmpty {
                Text(desc)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(8)
            }
            if !fix.tagList.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 5) {
                        ForEach(fix.tagList) { tag in
                            Text(tag.name)
                                .font(.caption2.weight(.semibold))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 3)
                                .background(Color(uiColor: .tertiarySystemFill), in: Capsule())
                        }
                    }
                }
            }
            if fix.manifestAvailable || fix.fixAvailable {
                HStack(spacing: 8) {
                    if fix.manifestAvailable {
                        Button {
                            Task { await store.applyManifest(game: game, fix: fix) }
                        } label: {
                            Text(store.isBusy(fix.id, slot: "manifest") ? "Installing…" : "Install Manifest")
                        }
                        .buttonStyle(.bordered)
                        .disabled(anyBusy)
                    }
                    if fix.fixAvailable {
                        if store.isApplied(fix.id) {
                            Label("Applied", systemImage: "checkmark.circle.fill")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.green)
                            Button("Revert") {
                                Task { await store.revertFix(game: game, fix: fix) }
                            }
                            .buttonStyle(.bordered)
                            .disabled(anyBusy)
                        } else {
                            Button {
                                Task { await store.applyFix(game: game, fix: fix) }
                            } label: {
                                Text(store.isBusy(fix.id, slot: "fix") ? "Applying…" : "Apply Fix")
                            }
                            .buttonStyle(.borderedProminent)
                            .disabled(anyBusy || !installed)
                        }
                    }
                }
                if fix.fixAvailable && !installed && !store.isApplied(fix.id) {
                    Text("Install the game first to apply the fix zip.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                if fix.manifestAvailable {
                    Text("Manifest installs a version-pinned .lua/manifests into Wine Steam; Apply Fix extracts the fix zip into the installed game folder.")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
            } else {
                Text("This entry has no downloadable files.").font(.caption2).foregroundStyle(.secondary)
            }
        }
        .padding(11)
        .background(Color(uiColor: .secondarySystemGroupedBackground),
                    in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}

// MARK: - Google Drive OAuth (loopback redirect + Safari login)

struct LuaingSafariView: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> SFSafariViewController {
        let controller = SFSafariViewController(url: url)
        controller.preferredControlTintColor = .systemRed
        return controller
    }

    func updateUIViewController(_ uiViewController: SFSafariViewController, context: Context) {}
}

final class LuaingGoogleAuthServer {
    let state: String
    let verifier: String
    let redirectURI: String
    let authURL: URL
    private var fd: Int32
    private let lock = NSLock()
    private var closed = false
    private var finished = false

    init() throws {
        state = UUID().uuidString.replacingOccurrences(of: "-", with: "")
        verifier = (UUID().uuidString + UUID().uuidString).replacingOccurrences(of: "-", with: "")
        let sock = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard sock >= 0 else {
            throw LuaingError.message("Could not start the Google sign-in listener.")
        }
        var yes: Int32 = 1
        _ = Darwin.setsockopt(sock, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr = in_addr(s_addr: Darwin.inet_addr("127.0.0.1"))
        let bound = withUnsafePointer(to: &addr) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { raw in
                Darwin.bind(sock, raw, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0, Darwin.listen(sock, 1) == 0 else {
            Darwin.close(sock)
            throw LuaingError.message("Could not listen for the Google sign-in callback.")
        }
        var actual = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &actual) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { raw in
                Darwin.getsockname(sock, raw, &length)
            }
        }
        fd = sock
        let port = UInt16(bigEndian: actual.sin_port)
        guard port != 0 else {
            Darwin.close(sock)
            throw LuaingError.message("Could not determine the Google sign-in callback port.")
        }
        redirectURI = "http://localhost:\(port)/callback"
        guard let url = LuaingClient.googleAuthURL(redirectURI: redirectURI, state: state,
                                                   challenge: LuaingClient.googleCodeChallenge(verifier)) else {
            Darwin.close(sock)
            throw LuaingError.message("Could not build the Google sign-in link.")
        }
        authURL = url
    }

    deinit {
        cancel()
    }

    func waitForCode() async throws -> String {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                guard let self else { return }
                let conn = Darwin.accept(self.fd, nil, nil)
                guard conn >= 0 else {
                    self.finish(.failure(LuaingError.message("Google sign-in was cancelled.")), continuation)
                    return
                }
                var buffer = [UInt8](repeating: 0, count: 8192)
                let count = buffer.withUnsafeMutableBytes { bytes in
                    Darwin.read(conn, bytes.baseAddress, bytes.count)
                }
                let request = count > 0 ? String(bytes: buffer[0..<count], encoding: .utf8) ?? "" : ""
                let firstLine = request.components(separatedBy: "\r\n").first ?? ""
                let parts = firstLine.split(separator: " ")
                let target = parts.count > 1 ? String(parts[1]) : "/"
                let components = URLComponents(string: "http://localhost\(target)")
                let items = components?.queryItems ?? []
                let code = items.first(where: { $0.name == "code" })?.value
                let error = items.first(where: { $0.name == "error" })?.value
                let returnedState = items.first(where: { $0.name == "state" })?.value
                let ok = code != nil && error == nil
                let title = ok ? "Google Drive connected" : "Google sign-in failed"
                let detail = ok ? "You can return to Madeira." : (error ?? "No authorization code received.")
                let html = "<!doctype html><html><head><meta name=\"viewport\" content=\"width=device-width\"><title>\(title)</title></head><body style=\"font-family:-apple-system;padding:32px;text-align:center\"><h2>\(title)</h2><p>\(detail)</p></body></html>"
                let body = Data(html.utf8)
                let header = "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
                var response = Data(header.utf8)
                response.append(body)
                response.withUnsafeBytes { bytes in
                    _ = Darwin.write(conn, bytes.baseAddress, bytes.count)
                }
                Darwin.close(conn)
                if let error, !error.isEmpty {
                    self.finish(.failure(LuaingError.message("Google sign-in failed: \(error)")), continuation)
                } else if let code, !code.isEmpty {
                    if returnedState != nil && returnedState != self.state {
                        self.finish(.failure(LuaingError.message("Google sign-in state mismatch. Try again.")), continuation)
                    } else {
                        self.finish(.success(code), continuation)
                    }
                } else {
                    self.finish(.failure(LuaingError.message("Google sign-in did not return a code.")), continuation)
                }
            }
        }
    }

    private func finish(_ result: Result<String, Error>, _ continuation: CheckedContinuation<String, Error>) {
        lock.lock()
        if finished {
            lock.unlock()
            return
        }
        finished = true
        lock.unlock()
        closeListener()
        continuation.resume(with: result)
    }

    func cancel() {
        lock.lock()
        let alreadyFinished = finished
        finished = true
        lock.unlock()
        closeListener()
        _ = alreadyFinished
    }

    private func closeListener() {
        lock.lock()
        if !closed {
            closed = true
            Darwin.shutdown(fd, SHUT_RDWR)
            Darwin.close(fd)
        }
        lock.unlock()
    }
}
