// SPDX-License-Identifier: GPL-3.0-or-later
// Fork-only Hydra store: the separate Hydra tab (sources + TorBox settings,
// discover grid, active downloads, pending imports) and the game detail sheet.
// All state and files stay in Hydra's own module; games join the normal
// Library only after the player picks the executable by hand.

import SwiftUI
import UIKit
import ImageIO

// MARK: images (small in-memory cache only)

final class HydraImageLoader {
    static let shared = HydraImageLoader()
    private let cache = NSCache<NSString, UIImage>()

    private init() {
        cache.totalCostLimit = 24 << 20
        cache.countLimit = 160
    }

    func image(urlString: String?, maxPixel: CGFloat) async -> UIImage? {
        guard let urlString, let url = URL(string: urlString),
              url.scheme?.lowercased() == "https",
              urlString.count < 2048 else { return nil }
        let key = "\(Int(maxPixel))|\(urlString)" as NSString
        if let cached = cache.object(forKey: key) { return cached }
        guard let (data, response) = try? await URLSession.shared.data(from: url),
              let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              data.count <= 12 << 20,
              let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let pixel = Int(max(64, maxPixel))
        guard let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: pixel,
            kCGImageSourceCreateThumbnailWithTransform: true,
        ] as CFDictionary) else { return nil }
        let image = UIImage(cgImage: thumbnail)
        let cost = max(1, thumbnail.width * thumbnail.height * 4)
        cache.setObject(image, forKey: key, cost: cost)
        return image
    }
}

struct HydraCoverView: View {
    let urlString: String?
    var maxPixel: CGFloat = 480

    @State private var image: UIImage?

    var body: some View {
        ZStack {
            Color(uiColor: .secondarySystemFill)
            if let image {
                Image(uiImage: image).resizable().scaledToFill()
            } else {
                Image(systemName: "gamecontroller.fill")
                    .font(.title2)
                    .foregroundStyle(.tertiary)
            }
        }
        .aspectRatio(16.0 / 9.0, contentMode: .fit)
        .frame(maxWidth: .infinity)
        .clipped()
        .task(id: urlString) {
            image = nil
            guard let loaded = await HydraImageLoader.shared.image(urlString: urlString, maxPixel: maxPixel) else { return }
            image = loaded
        }
        .accessibilityHidden(true)
    }
}

// MARK: Hydra tab root

struct HydraRootView: View {
    @ObservedObject private var store = HydraStore.shared
    @ObservedObject private var downloads = HydraDownloadCenter.shared
    @State private var query = ""
    @State private var showSettings = false
    @State private var selectedGameID: String?

    private var filteredGames: [HydraGame] {
        let wanted = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !wanted.isEmpty else { return store.games }
        return store.games.filter { game in
            if game.title.lowercased().contains(wanted) { return true }
            if game.platform?.lowercased().contains(wanted) == true { return true }
            return game.downloads.contains { download in
                download.sourceName.lowercased().contains(wanted)
                    || download.tags.contains(where: { $0.lowercased().contains(wanted) })
                    || download.fileSize.lowercased().contains(wanted)
            }
        }
    }

    var body: some View {
        NewLookScrollPage(refresh: { await store.refresh() }) { width in
            VStack(alignment: .leading, spacing: 18) {
                if let error = store.error {
                    Text(error)
                        .font(.subheadline)
                        .foregroundStyle(.red)
                }
                if !store.status.isEmpty {
                    Text(store.status).font(.subheadline).foregroundStyle(.secondary)
                }
                if !downloads.jobs.isEmpty {
                    downloadsSection
                }
                if !store.pendingImports.isEmpty {
                    pendingSection
                }
                if store.sources.isEmpty {
                    emptySources
                } else if store.games.isEmpty {
                    emptyGames
                } else if filteredGames.isEmpty {
                    ContentUnavailableView.search(text: query)
                } else {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 155), spacing: 14)], alignment: .leading, spacing: 16) {
                        ForEach(filteredGames) { game in
                            Button { selectedGameID = game.id } label: {
                                HydraGameCard(game: game,
                                              metadata: store.metadata[game.metadataKey],
                                              installed: store.isInstalled(game.id),
                                              pending: store.record(for: game.id)?.pending == true)
                            }
                            .buttonStyle(.plain)
                            .onAppear { store.requestMetadata(for: game.id) }
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button { showSettings = true } label: {
                    Label("Hydra Settings", systemImage: "gearshape")
                }
                .accessibilityLabel("Hydra Settings")
            }
        }
        .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: Text("Search Hydra games"))
        .autocorrectionDisabled()
        .textInputAutocapitalization(.never)
        .sheet(isPresented: $showSettings) {
            HydraSettingsView()
        }
        .sheet(isPresented: Binding(get: { selectedGameID != nil }, set: { if !$0 { selectedGameID = nil } })) {
            if let id = selectedGameID {
                HydraGameDetailView(gameID: id)
            }
        }
        .sheet(item: $store.importToChoose) { record in
            HydraProgramPicker(record: record)
        }
        .task { await store.start() }
    }

    private var emptySources: some View {
        VStack(alignment: .leading, spacing: 12) {
            Image(systemName: "shippingbox")
                .font(.largeTitle)
                .foregroundStyle(.secondary)
            Text("No Hydra sources yet").font(.title3.weight(.semibold))
            Text("Add a Hydra source link in Hydra Settings. Games from your sources appear here, with artwork and download choices.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
            Button {
                showSettings = true
            } label: {
                Label("Add a Hydra Source", systemImage: "plus")
            }
            .buttonStyle(.borderedProminent)
        }
        .padding(.vertical, 30)
    }

    private var emptyGames: some View {
        VStack(alignment: .leading, spacing: 12) {
            if store.isRefreshing {
                HStack(spacing: 10) {
                    ProgressView()
                    Text("Reading Hydra sources…").foregroundStyle(.secondary)
                }
            } else {
                Image(systemName: "tray").font(.largeTitle).foregroundStyle(.secondary)
                Text("No games found in these sources").font(.title3.weight(.semibold))
                Text("Check the source links or pull down to refresh.")
                    .font(.subheadline).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 30)
    }

    private var downloadsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Downloads").font(.headline)
            ForEach(downloads.jobs) { job in
                HStack(alignment: .top, spacing: 12) {
                    VStack(alignment: .leading, spacing: 5) {
                        Text(job.title).font(.subheadline.weight(.semibold)).lineLimit(2)
                        Text(jobLine(job)).font(.caption).foregroundStyle(job.state == .failed ? .red : .secondary)
                        if job.state == .downloading, job.totalBytes > 0 {
                            ProgressView(value: job.fraction)
                                .progressViewStyle(.linear)
                        } else if job.state == .downloading || job.state == .extracting || job.state == .checking {
                            ProgressView().scaleEffect(0.8)
                        }
                    }
                    Spacer(minLength: 8)
                    if job.state == .failed {
                        Button("Remove") { downloads.remove(job.id) }
                            .font(.caption)
                            .buttonStyle(.bordered)
                    } else {
                        Button("Cancel", role: .destructive) { downloads.cancel(job.id) }
                            .font(.caption)
                            .buttonStyle(.bordered)
                    }
                }
                .padding(12)
                .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color(uiColor: .secondarySystemGroupedBackground)))
            }
        }
    }

    private func jobLine(_ job: HydraDownloadJob) -> String {
        switch job.state {
        case .queued: return "Waiting its turn"
        case .checking: return job.message ?? "Checking links…"
        case .downloading:
            var line = "\(job.provider ?? "Download") · \(HydraFormat.displayBytes(job.doneBytes))"
            if job.totalBytes > 0 { line += " / \(HydraFormat.displayBytes(job.totalBytes))" }
            if job.bytesPerSecond > 1 { line += " · \(HydraFormat.displayBytes(Int64(job.bytesPerSecond)))/s" }
            return line
        case .extracting: return "Unpacking archive…"
        case .waitingForExe: return "Downloaded — choose the program"
        case .failed: return job.message ?? "Download failed"
        }
    }

    private var pendingSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Waiting for a program").font(.headline)
            ForEach(store.pendingImports) { record in
                HStack(alignment: .top, spacing: 12) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(record.title).font(.subheadline.weight(.semibold))
                        Text("Extracted · choose its .exe to add it to the Library")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 8)
                    Button("Choose Program") { store.selectImport(record) }
                        .font(.caption.weight(.semibold))
                        .buttonStyle(.borderedProminent)
                    Button(role: .destructive) { store.discardPending(recordID: record.id) } label: {
                        Image(systemName: "trash")
                    }
                    .font(.caption)
                    .buttonStyle(.bordered)
                    .accessibilityLabel("Remove \(record.title)")
                }
                .padding(12)
                .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color(uiColor: .secondarySystemGroupedBackground)))
            }
        }
    }
}

struct HydraGameCard: View {
    let game: HydraGame
    let metadata: HydraGameMetadata?
    let installed: Bool
    let pending: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            ZStack(alignment: .topTrailing) {
                HydraCoverView(urlString: metadata?.coverURL, maxPixel: 420)
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                if installed {
                    badge("In Library", color: .green)
                } else if pending {
                    badge("Choose Program", color: .orange)
                } else if game.downloads.count > 1 {
                    badge("\(game.downloads.count) versions", color: .accentColor)
                }
            }
            Text(metadata?.title ?? game.title)
                .font(.subheadline.weight(.semibold))
                .lineLimit(2)
                .multilineTextAlignment(.leading)
                .foregroundStyle(.primary)
            HStack(spacing: 6) {
                if let platform = game.platform {
                    Text(HydraTitle.platformName(platform) ?? platform)
                        .font(.caption2.weight(.medium))
                        .lineLimit(1)
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(Capsule().fill(Color(uiColor: .tertiarySystemFill)))
                        .foregroundStyle(.secondary)
                }
                if let year = metadata?.releaseYear {
                    Text(String(year)).font(.caption2).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }
            if let size = game.downloads.first?.fileSize, !size.isEmpty {
                Text(size).font(.caption2).foregroundStyle(.tertiary).lineLimit(1)
            }
        }
    }

    private func badge(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 7).padding(.vertical, 4)
            .background(Capsule().fill(color.opacity(0.92)))
            .foregroundStyle(.white)
            .padding(7)
            .lineLimit(1)
    }
}

// MARK: game detail

struct HydraGameDetailView: View {
    let gameID: String
    @ObservedObject private var store = HydraStore.shared
    @ObservedObject private var downloads = HydraDownloadCenter.shared
    @Environment(\.dismiss) private var dismiss
    @State private var chosenDownloadID: String?
    @State private var pickerRecord: HydraImportRecord?

    private var game: HydraGame? { store.game(gameID) }
    private var metadata: HydraGameMetadata? {
        guard let key = game?.metadataKey else { return nil }
        return store.metadata[key]
    }
    private var chosenDownload: HydraFeedDownload? {
        guard let game else { return nil }
        if let chosenDownloadID, let found = game.downloads.first(where: { $0.id == chosenDownloadID }) { return found }
        return game.downloads.first
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if let game {
                        detailContent(game)
                    } else {
                        ContentUnavailableView("Game unavailable", systemImage: "questionmark.circle",
                                               description: Text("Refresh the Hydra sources and try again."))
                    }
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 12)
            }
            .background(Color(uiColor: .systemGroupedBackground))
            .navigationTitle(game?.title ?? "Hydra Game")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .task(id: gameID) {
                await store.loadDescription(for: gameID)
            }
        }
        .sheet(item: $pickerRecord) { record in
            HydraProgramPicker(record: record)
        }
    }

    @ViewBuilder
    private func detailContent(_ game: HydraGame) -> some View {
        HydraCoverView(urlString: metadata?.coverURL, maxPixel: 900)
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        VStack(alignment: .leading, spacing: 6) {
            Text(metadata?.title ?? game.title).font(.title2.weight(.bold))
            HStack(spacing: 8) {
                if let platform = game.platform {
                    Text(HydraTitle.platformName(platform) ?? platform)
                        .font(.caption.weight(.medium))
                        .padding(.horizontal, 8).padding(.vertical, 3)
                        .background(Capsule().fill(Color(uiColor: .tertiarySystemFill)))
                }
                if let year = metadata?.releaseYear { Text(String(year)).font(.caption).foregroundStyle(.secondary) }
            }
            if let genres = metadata?.genres, !genres.isEmpty {
                Text(genres.joined(separator: " · ")).font(.caption).foregroundStyle(.secondary)
            }
        }
        if let description = metadata?.description, !description.isEmpty {
            Text(description).font(.subheadline).foregroundStyle(.secondary)
        }
        if let record = store.record(for: game.id), record.libraryEntryID != nil {
            HStack(spacing: 8) {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                Text("Already in your Library").font(.subheadline.weight(.semibold))
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color(uiColor: .secondarySystemGroupedBackground)))
        } else if let record = store.record(for: game.id), record.pending {
            Button {
                pickerRecord = record
            } label: {
                Label("Choose Program…", systemImage: "app.dashed")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
        }

        if let job = downloads.job(for: game.id), job.state != .failed {
            VStack(alignment: .leading, spacing: 6) {
                Text(jobTitle(job)).font(.subheadline.weight(.semibold))
                if job.state == .downloading, job.totalBytes > 0 {
                    ProgressView(value: job.fraction).progressViewStyle(.linear)
                } else if job.state == .downloading || job.state == .checking || job.state == .extracting {
                    ProgressView()
                }
                if let message = job.message, !message.isEmpty {
                    Text(message).font(.caption).foregroundStyle(.secondary)
                }
                Button("Cancel download", role: .destructive) { downloads.cancel(job.id) }
                    .font(.caption)
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color(uiColor: .secondarySystemGroupedBackground)))
        } else {
            VStack(alignment: .leading, spacing: 8) {
                Text("Download versions").font(.headline)
                ForEach(game.downloads) { download in
                    Button {
                        chosenDownloadID = download.id
                    } label: {
                        HStack(alignment: .top, spacing: 10) {
                            Image(systemName: chosenDownload?.id == download.id ? "largecircle.fill.circle" : "circle")
                                .foregroundStyle(chosenDownload?.id == download.id ? Color.accentColor : Color.secondary)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(download.sourceName).font(.subheadline.weight(.semibold)).foregroundStyle(.primary)
                                HStack(spacing: 8) {
                                    if !download.fileSize.isEmpty { Text(download.fileSize) }
                                    if let date = HydraFormat.displayDate(download.uploadDate) { Text(date) }
                                    if let platform = download.platform { Text(HydraTitle.platformName(platform) ?? platform) }
                                }
                                .font(.caption).foregroundStyle(.secondary)
                                if !download.tags.isEmpty {
                                    Text(download.tags.joined(separator: " · "))
                                        .font(.caption2).foregroundStyle(.tertiary).lineLimit(2)
                                }
                                if !download.magnets.isEmpty {
                                    Text(download.directAttempts.isEmpty ? "Torrent · needs TorBox cache" : "TorBox cache first, else direct download")
                                        .font(.caption2).foregroundStyle(.secondary)
                                } else if !download.directAttempts.isEmpty {
                                    Text("Direct download").font(.caption2).foregroundStyle(.secondary)
                                }
                            }
                            Spacer(minLength: 0)
                        }
                        .padding(11)
                        .background(RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(Color(uiColor: chosenDownload?.id == download.id ? .tertiarySystemGroupedBackground : .secondarySystemGroupedBackground)))
                    }
                    .buttonStyle(.plain)
                }
                if let chosen = chosenDownload {
                    Button {
                        downloads.enqueue(gameID: game.id, title: game.title, download: chosen)
                        dismiss()
                    } label: {
                        Label("Download", systemImage: "arrow.down.circle.fill")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .disabled(store.isInstalled(game.id))
                }
                if let job = downloads.job(for: game.id), job.state == .failed {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(job.message ?? "Download failed").font(.caption).foregroundStyle(.red)
                        Button("Dismiss failed download") { downloads.remove(job.id) }
                            .font(.caption)
                    }
                }
            }
        }
    }

    private func jobTitle(_ job: HydraDownloadJob) -> String {
        switch job.state {
        case .queued: return "Waiting its turn"
        case .checking: return "Checking links…"
        case .downloading: return "\(job.provider ?? "Download") · \(Int(job.fraction * 100))%"
        case .extracting: return "Unpacking…"
        case .waitingForExe: return "Choose the program"
        case .failed: return "Download failed"
        }
    }
}

// MARK: program picker

struct HydraProgramPicker: View {
    let record: HydraImportRecord
    @Environment(\.dismiss) private var dismiss
    @State private var saving = false

    var body: some View {
        NavigationStack {
            ExecutableBrowser(folder: HydraStoreFiles.drive.appendingPathComponent(record.folder, isDirectory: true)) { entry in
                guard !saving else { return }
                saving = true
                Task { @MainActor in
                    let done = await HydraStore.shared.completeImport(recordID: record.id, picked: entry)
                    saving = false
                    if done { dismiss() }
                }
            }
            .overlay {
                if saving {
                    ProgressView("Adding to Library…")
                        .padding(18)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                }
            }
        }
    }
}

// MARK: settings (sources, TorBox and download workers)

struct HydraSettingsView: View {
    @ObservedObject private var store = HydraStore.shared
    @Environment(\.dismiss) private var dismiss
    @State private var sourceURL = ""
    @State private var adding = false
    @State private var token = ""
    @State private var connecting = false
    @State private var workers = HydraSettings.workerCount
    @State private var message: String?
    @State private var error: String?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    if store.torBoxConnected {
                        LabeledContent("Account", value: store.torBoxAccount?.label ?? "Connected")
                        Button("Disconnect TorBox", role: .destructive) {
                            store.disconnectTorBox()
                            message = "TorBox disconnected."
                        }
                    } else {
                        SecureField("TorBox API token", text: $token)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        Button(connecting ? "Checking…" : "Connect TorBox") {
                            connect()
                        }
                        .disabled(connecting || token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                    if let error {
                        Text(error).font(.caption).foregroundStyle(.red)
                    } else if let message {
                        Text(message).font(.caption).foregroundStyle(.secondary)
                    }
                } header: {
                    Text("TorBox")
                } footer: {
                    Text("Torrents are checked on TorBox first. If a torrent is already cached there, Madeira downloads it from TorBox; otherwise it uses the source's direct link on this device without adding anything to TorBox. Get an API token at torbox.app/settings.")
                }

                Section {
                    Stepper(value: $workers, in: HydraSettings.workerRange) {
                        LabeledContent("Download workers", value: "\(workers)")
                    }
                    .onChange(of: workers) { _, value in
                        HydraSettings.workerCount = value
                    }
                } header: {
                    Text("Direct downloads")
                } footer: {
                    Text("Parallel connections used for direct (non-torrent) downloads. Higher can be faster on good Wi-Fi; lower uses less memory and connections. TorBox files use one connection per file.")
                }

                Section {
                    if store.sources.isEmpty {
                        Text("No Hydra sources added yet.").foregroundStyle(.secondary)
                    }
                    ForEach(store.sources) { source in
                        VStack(alignment: .leading, spacing: 5) {
                            HStack {
                                Toggle(isOn: Binding(
                                    get: { store.sources.first(where: { $0.id == source.id })?.enabled ?? source.enabled },
                                    set: { newValue in Task { await store.setSource(source.id, enabled: newValue) } }
                                )) {
                                    Text(source.name).font(.subheadline.weight(.semibold))
                                }
                                Button(role: .destructive) {
                                    store.removeSource(source.id)
                                } label: {
                                    Image(systemName: "trash")
                                }
                                .accessibilityLabel("Remove \(source.name)")
                            }
                            Text(source.urlString)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                            if let lastError = source.lastError, !lastError.isEmpty {
                                Text(lastError).font(.caption2).foregroundStyle(.orange).lineLimit(2)
                            }
                        }
                    }
                    Button {
                        Task { await store.refresh() }
                    } label: {
                        Label(store.isRefreshing ? "Refreshing…" : "Refresh Sources", systemImage: "arrow.clockwise")
                    }
                    .disabled(store.isRefreshing)
                } header: {
                    Text("Hydra sources")
                } footer: {
                    Text("Paste a Hydra download-source JSON link (with a name and a downloads list). Only feed data and small game metadata are cached; full archives are never kept as cache.")
                }

                Section {
                    TextField("https://…/source.json", text: $sourceURL)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Button(adding ? "Adding…" : "Add Source") { addSource() }
                        .disabled(adding || sourceURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                } header: {
                    Text("Add a source")
                }
            }
            .navigationTitle("Hydra Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .onChange(of: sourceURL) { _, _ in error = nil; message = nil }
            .onChange(of: token) { _, _ in error = nil; message = nil }
        }
    }

    private func connect() {
        guard !connecting else { return }
        connecting = true
        error = nil
        message = nil
        let value = token
        Task { @MainActor in
            do {
                try await store.connectTorBox(token: value)
                connecting = false
                token = ""
                message = "TorBox connected."
            } catch {
                connecting = false
                self.error = error.localizedDescription
            }
        }
    }

    private func addSource() {
        guard !adding else { return }
        adding = true
        error = nil
        message = nil
        let value = sourceURL
        Task { @MainActor in
            do {
                let added = try await store.addSource(urlString: value)
                adding = false
                sourceURL = ""
                message = "Added \(added.name)."
            } catch {
                adding = false
                self.error = error.localizedDescription
            }
        }
    }
}
