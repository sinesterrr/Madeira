// SPDX-License-Identifier: GPL-3.0-or-later
// Fork-only Luaing tab: search Steam, sign in to LuaTools, add a game to the
// Steam library as not installed, then download it from Stores -> Steam like
// any other Steam game.

import SwiftUI

struct LuaingRootView: View {
    @ObservedObject private var store = LuaingStore.shared
    @ObservedObject private var steam = SteamOwnedLibrary.shared
    @State private var selectedGame: LuaingSearchResult?
    @State private var code = ""
    @State private var showSettings = false

    var body: some View {
        NewLookScrollPage(refresh: { await store.searchNow(); await store.refreshAddedGames(force: true) }) { _ in
            VStack(alignment: .leading, spacing: 16) {
                if store.signedIn {
                    signedInRow
                } else {
                    signInCard
                }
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
                if store.results.isEmpty && !store.searching && !store.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    ContentUnavailableView.search(text: store.query)
                } else if store.results.isEmpty {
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
                } else {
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
        .sheet(isPresented: $showSettings) {
            LuaingSettingsSheet()
        }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button { showSettings = true } label: {
                    Image(systemName: "gearshape")
                }
                .accessibilityLabel("Luaing Settings")
            }
        }
        .task { await store.start(); await store.refreshAddedGames() }
        .onAppear { store.refreshAdded() }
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
                    .foregroundStyle(steam.signedIn ? .secondary : .orange)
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
                .foregroundStyle(added ? .green : .tertiary)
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
                Section("LuaCloud cloud saves") {
                    Text(cloudEnabled ? "CloudRedirect enabled" : "CloudRedirect not enabled")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(cloudEnabled ? .green : .secondary)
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
            }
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
