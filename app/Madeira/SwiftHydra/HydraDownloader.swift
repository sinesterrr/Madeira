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

    private static func containsProgram(at root: URL) -> Bool {
        let exts: Set<String> = ["exe", "bat", "cmd"]
        guard let walker = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles]) else { return false }
        for case let url as URL in walker {
            if exts.contains(url.pathExtension.lowercased()) { return true }
        }
        return false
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
    static func prepare(temp: URL, staging: URL, password: String?,
                        progress: @escaping (UInt64, UInt64) -> Void = { _, _ in }) throws {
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
            guard containsProgram(at: staging) else {
                throw HydraError.message("This download does not contain a Windows program (.exe).")
            }
            return
        }

        // Loose files/folders (a portable game, a folder of files, or an
        // installer repack): move them into staging as they are.
        for entry in entries {
            try Task.checkCancellation()
            try move(entry, to: staging.appendingPathComponent(entry.lastPathComponent))
        }
        guard containsProgram(at: staging) else {
            throw HydraError.message("This download does not contain a Windows program (.exe).")
        }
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

@MainActor
final class HydraDownloadCenter: ObservableObject {
    static let shared = HydraDownloadCenter()

    @Published private(set) var jobs: [HydraDownloadJob] = []
    private var queue: [UUID] = []
    private var activeID: UUID?
    private var activeTask: Task<Void, Never>?

    private init() {}

    func job(for gameID: String) -> HydraDownloadJob? {
        jobs.first(where: { $0.gameID == gameID && $0.state != .failed })
            ?? jobs.first(where: { $0.gameID == gameID })
    }

    func enqueue(gameID: String, title: String, download: HydraFeedDownload) {
        let store = HydraStore.shared
        if jobs.contains(where: { $0.gameID == gameID && $0.state != .failed }) { return }
        if store.isInstalled(gameID) { return }
        var job = HydraDownloadJob(gameID: gameID, title: title, sourceName: download.sourceName, download: download)
        job.state = .queued
        jobs.append(job)
        queue.append(job.id)
        HydraLog.event("queued: \(download.sourceName) size=\(download.fileSize)")
        pump()
    }

    func cancel(_ id: UUID) {
        if queue.contains(id) {
            queue.removeAll(where: { $0 == id })
            jobs.removeAll(where: { $0.id == id })
            Self.cleanup(id)
            return
        }
        guard let index = jobs.firstIndex(where: { $0.id == id }) else { return }
        if activeID == id {
            // Let the running task observe cancellation and remove its partial files.
            activeTask?.cancel()
            jobs.remove(at: index)
        } else {
            jobs.remove(at: index)
            Self.cleanup(id)
        }
    }

    func remove(_ id: UUID) {
        if activeID == id { cancel(id); return }
        queue.removeAll(where: { $0 == id })
        jobs.removeAll(where: { $0.id == id })
        Self.cleanup(id)
    }

    private func update(_ id: UUID, _ change: (inout HydraDownloadJob) -> Void) {
        guard let index = jobs.firstIndex(where: { $0.id == id }) else { return }
        var copy = jobs[index]
        change(&copy)
        jobs[index] = copy
    }

    private func pump() {
        guard activeTask == nil, !queue.isEmpty else { return }
        let id = queue.removeFirst()
        guard jobs.contains(where: { $0.id == id }) else { pump(); return }
        activeID = id
        update(id) { $0.state = .checking; $0.message = "Checking links…" }
        activeTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.run(id)
        }
    }

    private func run(_ id: UUID) async {
        defer {
            activeID = nil
            activeTask = nil
            pump()
        }
        do {
            try await perform(id)
        } catch is CancellationError {
            Self.cleanup(id)
            HydraLog.event("download cancelled")
        } catch {
            if Task.isCancelled {
                Self.cleanup(id)
                HydraLog.event("download cancelled")
                return
            }
            Self.cleanup(id)
            update(id) {
                $0.state = .failed
                $0.message = error.localizedDescription
            }
            let reason = (error as? HydraError)?.errorDescription ?? error.localizedDescription
            HydraLog.event("download failed: \(String(reason.prefix(100)))")
        }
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
        try? fm.removeItem(at: temp)
        try? fm.removeItem(at: staging)
        try fm.createDirectory(at: temp, withIntermediateDirectories: true)
        try fm.createDirectory(at: staging.deletingLastPathComponent(), withIntermediateDirectories: true)

        // Resolve source: TorBox cache first for a torrent/magnet, else direct.
        update(id) { $0.state = .checking; $0.message = "Checking TorBox cache…" }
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
                           archiveLikely: attempts.contains(where: { $0.contains(where: { HydraFiles.isArchiveName($0) }) }))
            try await downloadDirect(id: id, job: job, attempts: attempts, temp: temp, staging: staging)
        }

        // Put the game folder in place.
        let metaKey = HydraStore.shared.game(job.gameID)?.metadataKey
        let meta = metaKey.flatMap { HydraStore.shared.metadata[$0] }
        let displayTitle = meta?.title ?? job.title
        let folderRoot = HydraStoreFiles.gamesRoot
        try fm.createDirectory(at: folderRoot, withIntermediateDirectories: true)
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

        let coverURL = meta?.coverURL
        let finishedBytes = jobs.first(where: { $0.id == id })?.doneBytes ?? 0
        let record = HydraImportRecord(
            gameID: job.gameID,
            title: displayTitle,
            sourceName: job.sourceName,
            folder: "Hydra/" + folderName,
            arguments: job.download.defaultCommandArgs ?? "",
            coverURL: coverURL,
            platform: job.download.platform,
            bytes: finishedBytes
        )
        HydraStore.shared.addImport(record)
        jobs.removeAll(where: { $0.id == id })
        HydraLog.event("extracted to Hydra folder; waiting for program choice")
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
                                    temp: URL, staging: URL) async throws {
        let fm = FileManager.default
        update(id) {
            $0.state = .downloading
            $0.provider = "TorBox cache"
            $0.totalBytes = manifest.totalSize
            $0.doneBytes = 0
            $0.message = "Downloading from TorBox cache…"
        }
        let client = HydraTorBoxClient(token: HydraTorBoxKeyStore.load() ?? "")
        let started = Date()
        var completed: Int64 = 0
        for (index, file) in manifest.files.enumerated() {
            try Task.checkCancellation()
            if index > 0 { try await Task.sleep(nanoseconds: 250_000_000) }
            let link = try await client.link(torrentID: manifest.torrentID, fileID: file.id)
            guard let relative = HydraFiles.safeRelativePath(file.path) else {
                throw HydraError.unsafePath(file.path)
            }
            let destination = temp.appendingPathComponent(relative)
            try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            let base = completed
            try await HydraHTTP.download(url: link, to: destination, workers: 1, expectedSize: file.size) { done, _ in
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

    // MARK: direct path

    private func downloadDirect(id: UUID, job: HydraDownloadJob, attempts: [[String]], temp: URL, staging: URL) async throws {
        let fm = FileManager.default
        let workers = HydraSettings.workerCount
        let started = Date()
        var lastError: Error = HydraError.noDownloadLink
        for (attemptIndex, urls) in attempts.enumerated() {
            try Task.checkCancellation()
            try? fm.removeItem(at: temp)
            try? fm.removeItem(at: staging)
            try fm.createDirectory(at: temp, withIntermediateDirectories: true)
            try fm.createDirectory(at: staging, withIntermediateDirectories: true)
            update(id) {
                $0.state = .downloading
                $0.provider = "Direct"
                $0.doneBytes = 0
                $0.totalBytes = HydraFormat.bytes(job.download.fileSize) ?? 0
                $0.bytesPerSecond = 0
                $0.message = "Downloading directly…"
            }
            do {
                var completed: Int64 = 0
                var usedNames = Set<String>()
                for (partIndex, raw) in urls.enumerated() {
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
                    let expected = urls.count == 1 ? HydraFormat.bytes(job.download.fileSize) : nil
                    try await HydraHTTP.download(url: url, to: destination, workers: workers, expectedSize: expected) { done, total in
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
                HydraLog.event("direct download finished parts=\(urls.count)")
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

    private func stage(temp: URL, staging: URL, password: String?, id: UUID) async throws {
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
        try await Task.detached(priority: .userInitiated) {
            try HydraDownloadStaging.prepare(temp: temp, staging: staging, password: passwordValue, progress: progress)
        }.value
    }
}
