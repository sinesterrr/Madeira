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
    @State private var showDownloads = false
    @State private var showDirectLink = false
    @State private var selectedGameID: String?

    private var activeDownloadCount: Int {
        downloads.jobs.filter { $0.state != .failed }.count
    }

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
                Text("Downloads are unzipped into drive_c/Hydra. Add the game manually in Madeira. Use the link button to download any file link; archives are extracted and removed, other files are kept in drive_c/Hydra. Tap the download button next to the gear to see all Hydra downloads and progress.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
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
                                              installed: store.isInstalled(game.id))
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
            ToolbarItemGroup(placement: .topBarTrailing) {
                Button { showDirectLink = true } label: {
                    Image(systemName: "link.badge.plus")
                }
                .accessibilityLabel("Download a Link")
                Button { showDownloads = true } label: {
                    ZStack(alignment: .topTrailing) {
                        Image(systemName: "arrow.down.circle")
                        if activeDownloadCount > 0 {
                            Text("\(min(activeDownloadCount, 99))")
                                .font(.system(size: 10, weight: .bold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 4)
                                .padding(.vertical, 1)
                                .background(Capsule().fill(Color.red))
                                .offset(x: 11, y: -9)
                        }
                    }
                }
                .accessibilityLabel("Hydra Downloads")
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
        .sheet(isPresented: $showDownloads) {
            HydraDownloadsView()
        }
        .sheet(isPresented: $showDirectLink) {
            HydraDirectLinkView()
        }
        .sheet(isPresented: Binding(get: { selectedGameID != nil }, set: { if !$0 { selectedGameID = nil } })) {
            if let id = selectedGameID {
                HydraGameDetailView(gameID: id)
            }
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

}

struct HydraGameCard: View {
    let game: HydraGame
    let metadata: HydraGameMetadata?
    let installed: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            ZStack(alignment: .topTrailing) {
                HydraCoverView(urlString: metadata?.coverURL, maxPixel: 420)
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                if installed {
                    badge("In Library", color: .green)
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
    @State private var chosenLinkID: String?

    private var game: HydraGame? { store.game(gameID) }
    private var metadata: HydraGameMetadata? {
        guard let key = game?.metadataKey else { return nil }
        return store.metadata[key]
    }
    private var allLinks: [(download: HydraFeedDownload, link: HydraDownloadLink)] {
        guard let game else { return [] }
        return game.downloads.flatMap { download in
            download.links.map { (download: download, link: $0) }
        }
    }
    private var chosenSelection: (download: HydraFeedDownload, link: HydraDownloadLink)? {
        if let chosenLinkID, let found = allLinks.first(where: { $0.link.id == chosenLinkID }) {
            return found
        }
        return allLinks.first(where: { $0.link.route.isSupported }) ?? allLinks.first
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
            .onChange(of: gameID) { _, _ in chosenLinkID = nil }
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

        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Download versions").font(.headline)
                Text("All links from your sources — Torrent, Hoster and Direct").font(.caption).foregroundStyle(.secondary)
            }
            ForEach(game.downloads) { download in
                let downloadLinks = download.links
                VStack(alignment: .leading, spacing: 8) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(download.displayTitle).font(.subheadline.weight(.bold)).multilineTextAlignment(.leading)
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
                    }
                    if downloadLinks.isEmpty {
                        Text("No links in this version.").font(.caption).foregroundStyle(.secondary)
                    } else {
                        ForEach(downloadLinks) { link in
                            HydraDownloadLinkRow(
                                link: link,
                                selected: chosenSelection?.link.id == link.id,
                                torBoxConnected: store.torBoxConnected
                            ) {
                                if link.route.isSupported { chosenLinkID = link.id }
                            }
                        }
                    }
                }
                .padding(12)
                .background(RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(Color(uiColor: .secondarySystemGroupedBackground)))
            }
            if let chosen = chosenSelection {
                VStack(spacing: 5) {
                    Button {
                        downloads.enqueue(gameID: game.id, title: game.title, download: chosen.download, link: chosen.link)
                        dismiss()
                    } label: {
                        Label(downloadButtonTitle(chosen.link), systemImage: "arrow.down.circle.fill")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .disabled(store.isInstalled(game.id) || !chosen.link.route.isSupported)
                    Text("Selected: \(chosen.link.kind.label) · \(routeText(chosen.link)) · \(chosen.link.sourceName)")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
            }
            if let job = downloads.job(for: game.id), job.state == .failed {
                HStack(spacing: 8) {
                    Text(job.message ?? "Download failed").font(.caption).foregroundStyle(.red)
                    Spacer(minLength: 0)
                    Button("Dismiss") { downloads.remove(job.id) }.font(.caption)
                }
            }
        }
    }

    private func routeText(_ link: HydraDownloadLink) -> String {
        switch link.route {
        case .torBoxTorrent, .torBoxWeb: return store.torBoxConnected ? "TorBox tried" : "TorBox needed"
        case .directPhone: return "Direct"
        case .unsupported: return "Not supported"
        }
    }

    private func downloadButtonTitle(_ link: HydraDownloadLink) -> String {
        switch link.route {
        case .torBoxTorrent, .torBoxWeb: return "Download selected · TorBox"
        case .directPhone: return "Download selected · Direct"
        case .unsupported: return "Not supported"
        }
    }
}

// MARK: download badges and queue

private extension HydraDownloadLinkKind {
    var badgeColor: Color {
        switch self {
        case .torrent: return .purple
        case .hoster(_): return .orange
        case .directFile: return .teal
        case .torrentFile: return .orange
        case .link: return .gray
        }
    }
}

private struct HydraBadge: View {
    let text: String
    let color: Color

    var body: some View {
        Text(text.uppercased())
            .font(.caption2.weight(.bold))
            .lineLimit(1)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Capsule().fill(color.opacity(0.18)))
            .foregroundStyle(color)
    }
}

private struct HydraLinkBadges: View {
    let link: HydraDownloadLink
    let torBoxConnected: Bool

    var body: some View {
        HStack(spacing: 4) {
            HydraBadge(text: link.kind.label, color: link.kind.badgeColor)
            HydraBadge(text: routeText, color: routeColor)
            HydraBadge(text: link.sourceName, color: .gray)
        }
    }

    private var routeText: String {
        switch link.route {
        case .torBoxTorrent, .torBoxWeb: return torBoxConnected ? "TorBox tried" : "TorBox needed"
        case .directPhone: return "Direct"
        case .unsupported: return "Not supported"
        }
    }

    private var routeColor: Color {
        switch link.route {
        case .torBoxTorrent, .torBoxWeb: return torBoxConnected ? .blue : .orange
        case .directPhone: return .green
        case .unsupported: return .red
        }
    }
}

private struct HydraDownloadLinkRow: View {
    let link: HydraDownloadLink
    let selected: Bool
    let torBoxConnected: Bool
    let onSelect: () -> Void

    var body: some View {
        Button(action: onSelect) {
            HStack(alignment: .top, spacing: 9) {
                Image(systemName: selected ? "largecircle.fill.circle" : "circle")
                    .font(.subheadline)
                    .foregroundStyle(selected ? Color.accentColor : Color.secondary)
                VStack(alignment: .leading, spacing: 4) {
                    HydraLinkBadges(link: link, torBoxConnected: torBoxConnected)
                    Text(link.address + (link.partCount > 1 ? " · \(link.partCount) parts" : ""))
                        .font(.caption.monospaced())
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(linkNote)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                }
                Spacer(minLength: 0)
            }
            .padding(10)
            .background(RoundedRectangle(cornerRadius: 11, style: .continuous)
                .fill(Color(uiColor: selected ? .tertiarySystemGroupedBackground : .secondarySystemGroupedBackground)))
            .overlay(RoundedRectangle(cornerRadius: 11, style: .continuous)
                .stroke(selected ? Color.accentColor.opacity(0.8) : Color.clear, lineWidth: 1.5))
            .opacity(link.route.isSupported ? 1 : 0.82)
        }
        .buttonStyle(.plain)
        .disabled(!link.route.isSupported)
    }

    private var linkNote: String {
        switch link.kind {
        case .torrent:
            return "Checks TorBox torrent cache first · \(HydraSettings.torBoxWorkerCount) TorBox workers."
        case .hoster(let name):
            switch link.route {
            case .torBoxWeb: return "TorBox cache checked first, then hoster fetch · \(HydraSettings.torBoxWorkerCount) TorBox workers."
            case .directPhone: return "Resolved on phone, no TorBox."
            case .unsupported: return "Shown so you know it exists; cannot download."
            default: return name
            }
        case .directFile:
            return "Phone download · \(HydraSettings.workerCount) workers · background."
        case .torrentFile:
            return "Torrent file link; not downloadable here."
        case .link:
            return "This link format is not supported."
        }
    }
}

struct HydraDirectLinkView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var link = ""
    @State private var error: String?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("https://… or magnet:?xt=…", text: $link)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Button("Download") { start() }
                        .disabled(link.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    if let error {
                        Text(error).font(.caption).foregroundStyle(.red)
                    }
                } header: {
                    Text("Any download link")
                } footer: {
                    Text("Paste a direct file link or a supported hoster link. ZIP, 7z, RAR and other archives are extracted into drive_c/Hydra and the archive file is deleted. Any other file is downloaded and kept directly in drive_c/Hydra. Torrents and hoster links use TorBox when connected.")
                }
            }
            .navigationTitle("Download Link")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
            .onChange(of: link) { _, _ in error = nil }
        }
    }

    private func start() {
        do {
            try HydraDownloadCenter.shared.enqueueDirectLink(link)
            dismiss()
        } catch {
            self.error = error.localizedDescription
        }
    }
}

struct HydraDownloadsView: View {
    @ObservedObject private var store = HydraStore.shared
    @ObservedObject private var downloads = HydraDownloadCenter.shared
    @Environment(\.dismiss) private var dismiss

    private var activeJobs: [HydraDownloadJob] {
        downloads.jobs.filter { $0.state == .checking || $0.state == .downloading || $0.state == .extracting }
    }
    private var pausedJobs: [HydraDownloadJob] { downloads.jobs.filter { $0.state == .paused } }
    private var waitingJobs: [HydraDownloadJob] { downloads.jobs.filter { $0.state == .queued } }
    private var failedJobs: [HydraDownloadJob] { downloads.jobs.filter { $0.state == .failed } }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: "arrow.down.circle.fill")
                            .foregroundStyle(.green)
                        Text("Direct downloads keep running in the background when you leave Madeira. TorBox cloud fetching continues too and reconnects when you come back.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color.green.opacity(0.10)))

                    if downloads.jobs.isEmpty {
                        ContentUnavailableView("No Hydra downloads", systemImage: "arrow.down.circle",
                                               description: Text("Downloads you start in Hydra appear here."))
                            .padding(.vertical, 40)
                    } else {
                        jobSection("Active", activeJobs)
                        jobSection("Paused", pausedJobs)
                        jobSection("Waiting", waitingJobs)
                        jobSection("Failed", failedJobs)
                    }
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 12)
            }
            .background(Color(uiColor: .systemGroupedBackground))
            .navigationTitle("Hydra Downloads")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }

    @ViewBuilder
    private func jobSection(_ title: String, _ jobs: [HydraDownloadJob]) -> some View {
        if !jobs.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text(title).font(.headline)
                    Spacer()
                    Text("\(jobs.count)").font(.caption).foregroundStyle(.secondary)
                }
                ForEach(jobs) { job in
                    HydraJobCard(job: job, downloads: downloads, torBoxConnected: store.torBoxConnected)
                }
            }
        }
    }
}

private struct HydraJobCard: View {
    let job: HydraDownloadJob
    @ObservedObject var downloads: HydraDownloadCenter
    let torBoxConnected: Bool

    private var link: HydraDownloadLink? { job.link ?? job.download.links.first }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(job.title).font(.subheadline.weight(.bold)).lineLimit(2).multilineTextAlignment(.leading)
            if let link {
                HydraLinkBadges(link: link, torBoxConnected: torBoxConnected)
            }
            Text(statusLine).font(.caption).foregroundStyle(statusColor).lineLimit(2)
            if let jobInfo {
                Text(jobInfo).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
            }
            if job.state == .downloading, job.totalBytes > 0 {
                ProgressView(value: job.fraction).progressViewStyle(.linear)
            } else if job.state == .extracting, job.totalBytes > 0 {
                ProgressView(value: job.fraction).progressViewStyle(.linear).tint(.orange)
            } else if job.state == .checking || job.state == .downloading || job.state == .extracting {
                ProgressView().scaleEffect(0.8)
            } else if job.state == .paused, job.totalBytes > 0 {
                ProgressView(value: job.fraction).progressViewStyle(.linear).tint(.green)
            }
            HStack(spacing: 8) {
                controls
                Spacer(minLength: 0)
                if job.state == .downloading || job.state == .checking {
                    Label("Continues in background", systemImage: "arrow.down.circle")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous)
            .fill(Color(uiColor: .secondarySystemGroupedBackground)))
    }

    @ViewBuilder
    private var controls: some View {
        switch job.state {
        case .queued:
            Button("Cancel", role: .destructive) { downloads.cancel(job.id) }
                .font(.caption).buttonStyle(.bordered)
        case .checking, .downloading:
            Button("Pause") { downloads.pause(job.id) }
                .font(.caption).buttonStyle(.bordered)
            Button("Cancel", role: .destructive) { downloads.cancel(job.id) }
                .font(.caption).buttonStyle(.bordered)
        case .extracting:
            Button("Cancel", role: .destructive) { downloads.cancel(job.id) }
                .font(.caption).buttonStyle(.bordered)
        case .paused:
            Button("Resume") { downloads.resume(job.id) }
                .font(.caption).buttonStyle(.borderedProminent)
            Button("Remove", role: .destructive) { downloads.remove(job.id) }
                .font(.caption).buttonStyle(.bordered)
        case .failed:
            Button("Remove", role: .destructive) { downloads.remove(job.id) }
                .font(.caption).buttonStyle(.bordered)
        }
    }

    private var statusLine: String {
        switch job.state {
        case .queued:
            return "Waiting its turn"
        case .checking:
            return job.message ?? "Checking links…"
        case .downloading:
            let provider = job.provider ?? "Download"
            if job.totalBytes > 0 { return "\(provider) · \(Int(job.fraction * 100))%" }
            return job.message ?? provider
        case .extracting:
            let base = job.message ?? "Unpacking…"
            if job.totalBytes > 0 { return "\(base) \(Int(job.fraction * 100))%" }
            return base
        case .paused:
            var text = "Paused"
            if job.fraction > 0 { text += " · \(Int(job.fraction * 100))%" }
            if job.resumeAvailable { text += " · partial data kept" }
            if job.pausedByBackground { text += " (background time ended)" }
            return text
        case .failed:
            return job.message ?? "Download failed"
        }
    }

    private var jobInfo: String? {
        var parts: [String] = []
        if job.totalBytes > 0 {
            let done = min(max(0, job.doneBytes), job.totalBytes)
            let prefix = job.state == .extracting ? "Unpacked " : ""
            parts.append("\(prefix)\(HydraFormat.displayBytes(done)) / \(HydraFormat.displayBytes(job.totalBytes))")
        } else if job.doneBytes > 0 {
            parts.append(HydraFormat.displayBytes(job.doneBytes))
        }
        if job.state == .downloading, job.bytesPerSecond > 1 {
            parts.append("\(HydraFormat.displayBytes(Int64(job.bytesPerSecond)))/s")
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private var statusColor: Color {
        switch job.state {
        case .failed: return .red
        case .paused: return .orange
        default: return .secondary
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
    @State private var torBoxWorkers = HydraSettings.torBoxWorkerCount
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
                    Text("Torrents and supported hoster links are checked on TorBox cache first. Cached files download from TorBox; otherwise TorBox fetches the hoster into its cloud. Other links download directly on this device. Hoster sites TorBox does not support, or TorBox with no token, fall back to the source's direct link when one exists. Get an API token at torbox.app/settings.")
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
                    Text("Parallel connections used for direct phone downloads (and direct hoster downloads). Higher can be faster on good Wi-Fi; lower uses fewer connections. Applies to the next download. Direct downloads keep running when you leave Madeira and pause cleanly when background time ends.")
                }

                Section {
                    Stepper(value: $torBoxWorkers, in: HydraSettings.workerRange) {
                        LabeledContent("TorBox workers", value: "\(torBoxWorkers)")
                    }
                    .onChange(of: torBoxWorkers) { _, value in
                        HydraSettings.torBoxWorkerCount = value
                    }
                } header: {
                    Text("TorBox downloads")
                } footer: {
                    Text("Parallel connections used for files downloaded from TorBox (cached torrents and TorBox web downloads). Default is 12, matching Hydra Launcher's TorBox connection cap. Set 1 for a single stream. Applies to the next TorBox download; TorBox cloud queueing and unpacking are separate.")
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
