// SPDX-License-Identifier: GPL-3.0-or-later
// Fork-only Luaing tab: search Steam, sign in to LuaTools, then choose the
// native Madeira depot downloader or the Wine Steam + BetterSteamTools path.

import SwiftUI

struct LuaingRootView: View {
    @ObservedObject private var store = LuaingStore.shared
    @ObservedObject private var steam = SteamOwnedLibrary.shared
    @State private var selectedGame: LuaingSearchResult?
    @State private var code = ""

    var body: some View {
        NewLookScrollPage(refresh: { await store.searchNow() }) { _ in
            VStack(alignment: .leading, spacing: 16) {
                if store.signedIn {
                    signedInRow
                } else {
                    signInCard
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
                        Text("Search a Steam game. Add it with Madeira's native depot downloader, or install LuaTools + BetterSteamTools into Wine Steam so the game appears in Steam's library.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 24)
                } else {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 155), spacing: 14)], alignment: .leading, spacing: 16) {
                        ForEach(store.results) { game in
                            Button { selectedGame = game } label: {
                                LuaingGameCard(game: game)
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
        .task { await store.start() }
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
                Text(steam.signedIn ? "Steam signed in · native download ready" : "Steam not signed in · native download needs Settings › Steam")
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

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            LuaingCoverImage(url: game.coverURL ?? game.steamCover)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            Text(game.name)
                .font(.subheadline.weight(.semibold))
                .lineLimit(2)
                .multilineTextAlignment(.leading)
                .foregroundStyle(.primary)
            Text("App \(game.id)")
                .font(.caption2)
                .foregroundStyle(.tertiary)
        }
    }
}

struct LuaingJobRow: View {
    let job: LuaingJob

    private var color: Color {
        switch job.state {
        case .preparing: return .secondary
        case .downloading: return .accentColor
        case .done: return .green
        case .failed: return .red
        }
    }

    private var isActive: Bool {
        switch job.state {
        case .preparing, .downloading: return true
        case .done, .failed: return false
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(job.title).font(.subheadline.weight(.semibold)).lineLimit(1)
                Spacer(minLength: 0)
                Text(job.mode.title)
                    .font(.caption2.weight(.medium))
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .background(Capsule().fill(Color(uiColor: .tertiarySystemFill)))
                    .foregroundStyle(.secondary)
            }
            Text(job.message.isEmpty ? job.mode.title : job.message)
                .font(.caption)
                .foregroundStyle(color)
                .lineLimit(4)
            if isActive {
                if job.progress.totalBytes > 0 {
                    ProgressView(value: Double(min(job.progress.doneBytes, job.progress.totalBytes)),
                                 total: Double(job.progress.totalBytes))
                } else {
                    ProgressView()
                }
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
    @Environment(\.dismiss) private var dismiss
    @State private var sources: [String] = ["Luie"]
    @State private var source = UserDefaults.standard.string(forKey: "madeira.luaing.source") ?? "Luie"
    @State private var loadingSources = false

    private var latestJob: LuaingJob? {
        store.jobs.first { $0.appID == game.id }
    }
    private var active: Bool { store.hasActiveJob(for: game.id) }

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
                                HStack(spacing: 6) { ProgressView(); Text("Checking sources…").font(.caption).foregroundStyle(.secondary) }
                            }
                        }
                    }
                    sourceSection
                    Button {
                        start(.native)
                    } label: {
                        VStack(alignment: .leading, spacing: 3) {
                            Label("Download native", systemImage: "arrow.down.circle")
                                .font(.subheadline.weight(.semibold))
                            Text(LuaingMode.native.detail)
                                .font(.caption2)
                                .multilineTextAlignment(.leading)
                                .foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(active || !store.signedIn || !steam.signedIn)
                    if !steam.signedIn {
                        Text("Sign in to Steam in Settings › Steam for the native downloader.").font(.caption).foregroundStyle(.orange)
                    }
                    Button {
                        start(.steamUnlocker)
                    } label: {
                        VStack(alignment: .leading, spacing: 3) {
                            Label("Install via Steam unlocker", systemImage: "key.horizontal")
                                .font(.subheadline.weight(.semibold))
                            Text(LuaingMode.steamUnlocker.detail)
                                .font(.caption2)
                                .multilineTextAlignment(.leading)
                                .foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .buttonStyle(.bordered)
                    .disabled(active || !store.signedIn)
                    if let job = latestJob {
                        LuaingJobRow(job: job)
                    }
                    if !store.errorMessage.isEmpty {
                        Text(store.errorMessage).font(.caption).foregroundStyle(.red)
                    }
                    if !store.signedIn {
                        Text("Sign in to LuaTools at the top of the Luaing tab first.").font(.caption).foregroundStyle(.orange)
                    }
                }
                .padding(16)
            }
            .navigationTitle("Add to Steam")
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
                Text("LuaTools source").font(.caption).foregroundStyle(.secondary)
                Picker("LuaTools source", selection: $source) {
                    ForEach(sources, id: \.self) { name in
                        Text(name).tag(name)
                    }
                }
                .pickerStyle(.segmented)
                .onChange(of: source) { _, newValue in
                    UserDefaults.standard.set(newValue, forKey: "madeira.luaing.source")
                }
            }
        } else {
            HStack(spacing: 6) {
                Text("Source").font(.caption).foregroundStyle(.secondary)
                Text(source).font(.subheadline.weight(.medium))
            }
        }
    }

    private func loadSources() async {
        loadingSources = true
        let found = await store.sources(for: game.id)
        sources = found
        if !found.contains(source) { source = found.first ?? "Luie" }
        loadingSources = false
    }

    private func start(_ mode: LuaingMode) {
        let chosen = source
        Task {
            await store.install(game: game, source: chosen, mode: mode)
        }
    }
}
