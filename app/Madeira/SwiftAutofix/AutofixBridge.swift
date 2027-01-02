// SPDX-License-Identifier: GPL-3.0-or-later
// Fork-only native Autofix: T3 thread bridge and GitHub autofix catalog.

import Foundation
import Combine

@MainActor
final class AutofixCenter: ObservableObject {
    static let shared = AutofixCenter()

    @Published var enabled: Bool = AutofixSettings.enabled
    @Published var connected = false
    @Published var busy = false
    @Published var statusText = "Autofix is off."
    @Published var lastError: String?
    @Published var threadTitle = ""
    @Published var activity: [String] = []
    @Published var autofixes: [AutofixCatalogEntry] = []
    @Published var catalogStatus = ""
    @Published var selectedGameID: String = AutofixSettings.selectedGameID
    @Published var appliedAutofix: AutofixAppliedState?

    private var client: AutofixT3Client?
    private var pollTask: Task<Void, Never>?
    private var polling = false
    private var threadID = ""
    private var endpoint = ""
    private var token = ""
    private var lastPosition: Int?
    private var currentJobID = ""
    private let background = SteamDownloadBackground(source: "Autofix", suffix: "autofix")
    private var keepsBackground = false
    private var backgroundPaused = false
    private var heartbeat = 0

    private init() {
        if AutofixSettings.enabled { statusText = "Resuming Autofix…" }
        refreshAppliedState()
        background.attach(
            active: { [weak self] in self?.polling == true },
            pause: { [weak self] in self?.pauseForBackground() },
            resume: { [weak self] in self?.resumeAfterBackground() }
        )
    }

    // MARK: Settings and selection

    func resumeIfEnabled() {
        guard AutofixSettings.enabled, !polling else { return }
        enabled = true
        backgroundPaused = false
        AutofixLog.event("resuming saved Autofix session")
        startPolling()
    }

    /// Stop watching T3 and forget the running state so the next launch does not
    /// auto-resume. The saved token, thread and selected game stay in place.
    func stopAutofix() {
        enabled = false
        AutofixSettings.enabled = false
        backgroundPaused = false
        stopPolling()
        statusText = "Autofix stopped."
        lastError = nil
        logActivity("Stopped Autofix.")
        AutofixLog.event("stopped by user")
    }

    func disconnect() {
        stopAutofix()
    }

    func selectGame(_ id: String) {
        selectedGameID = id
        AutofixSettings.selectedGameID = id
        refreshAppliedState()
    }

    func refreshAppliedState() {
        if let entry = AutofixActions.selectedEntry() {
            appliedAutofix = AutofixActions.appliedState(entry: entry)
        } else {
            appliedAutofix = nil
        }
    }

    func clearToken() {
        AutofixKeyStore.delete()
        enabled = false
        AutofixSettings.enabled = false
        backgroundPaused = false
        stopPolling()
        lastError = nil
        statusText = "Token removed."
        AutofixLog.event("token cleared")
    }

    func tokenSaved() -> Bool {
        (AutofixKeyStore.load() ?? "").isEmpty == false
    }

    func saveAndConnect(endpoint newEndpoint: String, token newToken: String, thread newThread: String) async -> Bool {
        AutofixSettings.endpoint = newEndpoint
        AutofixSettings.threadID = newThread
        let trimmedToken = newToken.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedToken.isEmpty {
            guard AutofixKeyStore.save(trimmedToken) else {
                lastError = "Could not save the T3 token in the Keychain."
                statusText = "Not connected."
                return false
            }
        }
        guard loadSettings() != nil else { return false }
        stopPolling()
        startPolling()
        for _ in 0..<30 where !connected && lastError == nil {
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
        return connected
    }

    private func loadSettings() -> (endpoint: String, token: String, thread: String)? {
        let endpoint = AutofixSettings.endpoint
        let thread = AutofixSettings.threadID
        let token = AutofixKeyStore.load() ?? ""
        guard !token.isEmpty else {
            lastError = "Paste a T3 bearer token first."
            statusText = "Not connected."
            return nil
        }
        guard !thread.isEmpty else {
            lastError = "Paste the T3 thread ID or link first."
            statusText = "Not connected."
            return nil
        }
        guard let url = URL(string: endpoint), let scheme = url.scheme?.lowercased(),
              ["http", "https"].contains(scheme), url.host != nil else {
            lastError = "The T3 MCP URL is not valid."
            statusText = "Not connected."
            return nil
        }
        return (endpoint, token, thread)
    }

    // MARK: Polling

    private func startPolling() {
        guard !polling else { return }
        guard let settings = loadSettings() else {
            enabled = false
            AutofixSettings.enabled = false
            connected = false
            if let lastError { statusText = "Autofix failed: \(lastError)" }
            return
        }
        endpoint = settings.endpoint
        token = settings.token
        threadID = settings.thread
        polling = true
        backgroundPaused = false
        connected = false
        lastError = nil
        enabled = true
        AutofixSettings.enabled = true
        statusText = "Connecting to T3…"
        AutofixLog.event("bridge enabled")
        startBackgroundKeepAlive()
        pollTask?.cancel()
        pollTask = Task { [weak self] in
            guard let self = self else { return }
            await self.runLoop()
        }
    }

    private func stopPolling() {
        pollTask?.cancel()
        pollTask = nil
        polling = false
        connected = false
        client = nil
        stopBackgroundKeepAlive()
    }

    private func startBackgroundKeepAlive() {
        guard !keepsBackground else { return }
        keepsBackground = true
        heartbeat = 0
        background.downloadStarted(appID: 0, name: "Autofix")
        background.updateProgressTitle("Autofix active", subtitle: "Watching T3 thread · Madeira")
        background.progress(doneBytes: 0, totalBytes: 10_000)
    }

    private func stopBackgroundKeepAlive() {
        guard keepsBackground else { return }
        keepsBackground = false
        background.downloadEnded(appID: 0, name: "Autofix", outcome: .paused, queueEmpty: true)
    }

    private func heartbeatKeepAlive() {
        guard keepsBackground else { return }
        heartbeat = heartbeat >= 9999 ? 1 : heartbeat + 1
        background.progress(doneBytes: UInt64(heartbeat), totalBytes: 10_000)
    }

    private func pauseForBackground() {
        guard enabled else { return }
        backgroundPaused = true
        statusText = "Paused in background. Open Madeira to continue."
        logActivity("Paused in background.")
        AutofixLog.event("background time over; pausing")
        stopPolling()
        statusText = "Paused in background. Open Madeira to continue."
    }

    private func resumeAfterBackground() {
        guard enabled else { return }
        backgroundPaused = false
        if !polling {
            AutofixLog.event("active again; resuming T3 polling")
            startPolling()
        }
    }

    private func runLoop() async {
        defer {
            polling = false
            pollTask = nil
        }
        let newClient = AutofixT3Client(endpoint: endpoint, token: token)
        var connectedOnce = false
        while polling && !Task.isCancelled && !connectedOnce {
            do {
                let page = try await newClient.validateThread(threadID)
                guard polling, !Task.isCancelled else { return }
                client = newClient
                threadTitle = page.title
                connected = true
                if let saved = AutofixSettings.cursor(for: threadID), saved >= 0, saved <= page.nextPosition {
                    lastPosition = saved
                } else {
                    lastPosition = page.nextPosition
                    AutofixSettings.setCursor(page.nextPosition, for: threadID)
                }
                statusText = "Connected to T3 thread."
                logActivity("Connected to T3 thread: \(page.title.isEmpty ? threadID : page.title)")
                AutofixLog.event("watching T3 thread")
                lastError = nil
                connectedOnce = true
            } catch {
                guard polling, !Task.isCancelled else { return }
                if isThreadGone(error) {
                    fail("T3 thread is gone: \(error.localizedDescription)")
                    return
                }
                if isUnauthorized(error) {
                    fail("T3 token rejected: \(error.localizedDescription)")
                    return
                }
                lastError = "T3 connection error: \(error.localizedDescription)"
                statusText = "Reconnecting to T3…"
                AutofixLog.event("connect error: \(error.localizedDescription)")
                try? await Task.sleep(nanoseconds: 2_000_000_000)
            }
        }
        guard polling, !Task.isCancelled else { return }

        while polling && !Task.isCancelled {
            heartbeatKeepAlive()
            let startPosition = lastPosition ?? -1
            do {
                let page = try await newClient.readThread(threadID: threadID, afterPosition: startPosition, limit: 50)
                if !polling || Task.isCancelled { return }
                threadTitle = page.title
                connected = true
                let newItems = page.items
                    .filter { $0.position > startPosition }
                    .sorted { $0.position < $1.position }
                var cursor = startPosition
                for item in newItems {
                    if item.createdBy == "agent" && item.type == "assistant_message" {
                        if !item.status.isEmpty && item.status != "completed" {
                            break
                        }
                        if !polling || Task.isCancelled { return }
                        cursor = max(cursor, item.position)
                        lastPosition = cursor
                        AutofixSettings.setCursor(cursor, for: threadID)
                        await handleAgentMessage(item, client: newClient)
                    } else {
                        cursor = max(cursor, item.position)
                        lastPosition = cursor
                        AutofixSettings.setCursor(cursor, for: threadID)
                    }
                }
                if newItems.isEmpty {
                    statusText = page.status == "running" ? "T3 is working…" : "Watching T3 thread."
                }
            } catch {
                if !polling || Task.isCancelled { return }
                if isThreadGone(error) {
                    fail("T3 thread is gone: \(error.localizedDescription)")
                    return
                }
                if isUnauthorized(error) {
                    fail("T3 token rejected: \(error.localizedDescription)")
                    return
                }
                lastError = "T3 connection error: \(error.localizedDescription)"
                statusText = "Reconnecting to T3…"
                AutofixLog.event("poll error: \(error.localizedDescription)")
            }
            try? await Task.sleep(nanoseconds: 2_000_000_000)
        }
    }

    private func fail(_ message: String) {
        lastError = message
        statusText = "Autofix failed: \(message)"
        connected = false
        polling = false
        enabled = false
        backgroundPaused = false
        AutofixSettings.enabled = false
        pollTask?.cancel()
        stopBackgroundKeepAlive()
        AutofixLog.event("failed: \(message)")
        logActivity("Failed: \(message)")
    }

    private func isThreadGone(_ error: Error) -> Bool {
        let text = error.localizedDescription.lowercased()
        if text.contains("404") { return true }
        return text.contains("thread") && (text.contains("not found") || text.contains("does not exist")
            || text.contains("missing") || text.contains("unknown"))
    }

    private func isUnauthorized(_ error: Error) -> Bool {
        let text = error.localizedDescription.lowercased()
        return text.contains("401") || text.contains("403") || text.contains("token") || text.contains("unauthorized")
    }

    private func logActivity(_ line: String) {
        let clean = line.replacingOccurrences(of: "\n", with: " ")
        activity.append(clean)
        if activity.count > 60 { activity.removeFirst(activity.count - 60) }
    }

    // MARK: Watching and manual begin message

    /// Start polling and the background keep-alive without messaging T3. Safe to call
    /// on app launch, reconnect or after the app was restarted.
    func startWatching() async {
        if !polling {
            guard loadSettings() != nil else { return }
            startPolling()
            for _ in 0..<30 where !connected && lastError == nil {
                try? await Task.sleep(nanoseconds: 200_000_000)
            }
        }
        if connected, lastError == nil {
            statusText = "Autofix active — waiting for T3."
        }
    }

    /// Send the one-time [MADEIRA_AUTOFIX_START] message for the selected game. Only
    /// called from the separate UI button; never from resume/start/reconnect paths.
    func sendBeginFixingMessage() async {
        await startWatching()
        guard let client, connected else {
            if lastError == nil { lastError = "T3 is not connected yet." }
            return
        }
        guard let entry = AutofixActions.selectedEntry() else {
            lastError = "Select a game first."
            statusText = "Select a game."
            return
        }
        guard let info = try? await AutofixActions.execute(action: "get_game_info", arguments: [:]) else {
            lastError = "Could not read the selected game's info."
            return
        }
        currentJobID = UUID().uuidString
        let payload: [String: Any] = [
            "job_id": currentJobID,
            "game": entry.title,
            "selected_game": info.object["game"] ?? [:],
            "jit": info.object["jit"] ?? [:],
            "available_actions": AutofixActions.names,
            "autofix_catalog_url": AutofixSettings.catalogURL,
            "autofix_repo_folder": "Madeira/autofix/ (commit and push to GitHub main before refresh_autofixes)",
            "agents_md": "Madeira/autofix/AGENTS.md — read this first for all AutoFix tools, workflow and rules",
            "protocol": "Reply with a message containing AUTOFIX_ACTION followed by one JSON object, e.g.\nAUTOFIX_ACTION\n{\"action\":\"get_logs\",\"arguments\":{\"lines\":250}}\nMadeira answers with AUTOFIX_TOOL_RESULT and attachments in this same thread. Use get_game_info, list_files, upload_file, screenshot, run_game, stop_game, wait_game, configs and autofixes as needed. Never modify engine/Wine/FEX/DXMT code: always fix the game's own files/config. Once the game works, remove_autofix restores originals; keep the finished autofix in GitHub autofix/ and reply with a short summary.",
            "instructions": AutofixActions.instructions,
        ]
        let message = "[MADEIRA_AUTOFIX_START]\n" + AutofixJSON.prettyString(payload)
        do {
            statusText = "Sending game to T3…"
            try await client.sendMessage(threadID: threadID, message: message)
            lastError = nil
            statusText = "Waiting for T3…"
            logActivity("Sent \(entry.title) to T3")
            AutofixLog.event("start message sent for \(entry.title)")
        } catch {
            if isThreadGone(error) {
                fail("T3 thread is gone: \(error.localizedDescription)")
            } else if isUnauthorized(error) {
                fail("T3 token rejected: \(error.localizedDescription)")
            } else {
                lastError = "Could not send to T3: \(error.localizedDescription)"
                statusText = "Send failed."
                logActivity("Send failed: \(error.localizedDescription)")
            }
        }
    }

    // MARK: Incoming agent messages

    private func handleAgentMessage(_ item: AutofixThreadItem, client: AutofixT3Client) async {
        let directives = AutofixJSON.directives(in: item.text)
        let actions = directives.filter { $0.kind == "action" }
        if !actions.isEmpty {
            busy = true
            defer { busy = false }
            var results: [[String: Any]] = []
            var attachments: [AutofixOutgoingAttachment] = []
            for directive in actions.prefix(12) {
                let action = AutofixJSON.string(directive.payload["action"]) ?? ""
                let arguments = AutofixJSON.dictionary(directive.payload["arguments"])
                let id = AutofixJSON.string(directive.payload["id"]) ?? ""
                guard !action.isEmpty else { continue }
                statusText = "T3 asked: \(action)…"
                logActivity("Action: \(action)\(id.isEmpty ? "" : " (\(id))")")
                var resultObject: [String: Any] = [:]
                var errorText: String?
                do {
                    let result = try await AutofixActions.execute(action: action, arguments: arguments)
                    resultObject = result.object
                    attachments.append(contentsOf: result.attachments)
                } catch {
                    errorText = error.localizedDescription
                    AutofixLog.event("action \(action) failed: \(error.localizedDescription)")
                }
                var entry: [String: Any] = [
                    "id": id,
                    "action": action,
                    "ok": errorText == nil,
                    "result": resultObject,
                ]
                if let errorText { entry["error"] = errorText }
                results.append(entry)
            }
            let payload: [String: Any] = [
                "job_id": currentJobID,
                "results": results,
                "attachments_note": attachments.isEmpty ? "" : "Attachments are on this message.",
            ]
            let message = "AUTOFIX_TOOL_RESULT\n" + AutofixJSON.compactString(payload)
            do {
                try await client.sendMessage(threadID: threadID, message: message, attachments: attachments)
                lastError = nil
                statusText = "Waiting for T3…"
                for result in results {
                    let action = AutofixJSON.string(result["action"]) ?? "action"
                    let ok = (result["ok"] as? Bool) ?? false
                    logActivity("Result: \(action) \(ok ? "ok" : "failed")")
                }
            } catch {
                handleSendError(error)
            }
            return
        }

        let summary = item.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !summary.isEmpty {
            let oneLine = summary.replacingOccurrences(of: "\n", with: " ")
            logActivity("T3: \(String(oneLine.prefix(260)))")
            statusText = "T3 replied — check the thread."
        }
    }

    private func handleSendError(_ error: Error) {
        if isThreadGone(error) {
            fail("T3 thread is gone: \(error.localizedDescription)")
        } else if isUnauthorized(error) {
            fail("T3 token rejected: \(error.localizedDescription)")
        } else {
            lastError = "Could not send result to T3: \(error.localizedDescription)"
            statusText = "Send failed."
            logActivity("Send failed: \(error.localizedDescription)")
        }
    }

    // MARK: Autofix catalog and apply

    private func catalogRow(_ entry: AutofixCatalogEntry) -> [String: Any] {
        var row: [String: Any] = [
            "id": entry.id,
            "title": entry.title,
            "game": entry.game,
            "folder": entry.folder,
            "description": entry.description,
            "files": entry.files,
        ]
        if let steam = entry.steamAppID { row["steam_app_id"] = steam }
        if let exe = entry.exe { row["exe"] = exe }
        return row
    }

    func refreshCatalog(force: Bool = false) async throws -> [String: Any] {
        let entries = try await AutofixActions.fetchCatalog()
        autofixes = entries
        let selected = AutofixActions.selectedEntry()
        let matching = selected.map { entry in
            entries.filter { AutofixActions.gameMatches(steamAppID: $0.steamAppID, exe: $0.exe, title: $0.title, game: $0.game, entry: entry) }
        } ?? []
        catalogStatus = "\(entries.count) autofix(es), \(matching.count) for this game."
        return [
            "ok": true,
            "count": entries.count,
            "matching_count": matching.count,
            "autofixes": entries.map { catalogRow($0) },
        ]
    }

    func listAutofixesForSelected() async throws -> [String: Any] {
        if autofixes.isEmpty {
            autofixes = try await AutofixActions.fetchCatalog()
        }
        guard let entry = AutofixActions.selectedEntry() else {
            return ["ok": true, "count": 0, "autofixes": []]
        }
        let matching = autofixes.filter { AutofixActions.gameMatches(steamAppID: $0.steamAppID, exe: $0.exe, title: $0.title, game: $0.game, entry: entry) }
        catalogStatus = "\(matching.count) autofix(es) for \(entry.title)."
        return ["ok": true, "count": matching.count, "autofixes": matching.map { catalogRow($0) }]
    }

    func matchingAutofixes() -> [AutofixCatalogEntry] {
        guard let entry = AutofixActions.selectedEntry() else { return [] }
        return autofixes.filter { AutofixActions.gameMatches(steamAppID: $0.steamAppID, exe: $0.exe, title: $0.title, game: $0.game, entry: entry) }
    }

    func applyAutofix(id: String) async throws -> [String: Any] {
        guard let entry = AutofixActions.selectedEntry() else { throw AutofixActionError.noGame }
        if autofixes.isEmpty {
            autofixes = try await AutofixActions.fetchCatalog()
        }
        func choose() -> AutofixCatalogEntry? {
            let matching = autofixes.filter { AutofixActions.gameMatches(steamAppID: $0.steamAppID, exe: $0.exe, title: $0.title, game: $0.game, entry: entry) }
            if id.isEmpty { return matching.first }
            return matching.first(where: { $0.id == id }) ?? autofixes.first(where: { $0.id == id })
        }
        var chosen = choose()
        if chosen == nil {
            autofixes = try await AutofixActions.fetchCatalog()
            chosen = choose()
        }
        guard let chosen else {
            throw AutofixActionError.message(id.isEmpty ? "No autofix is available for the selected game. Tap Refresh autofixes." : "Autofix '\(id)' was not found in the catalog.")
        }
        let base = try AutofixActions.catalogBaseURL()
        guard let folderURL = AutofixJSON.relativeURL(base: base, path: chosen.folder) else {
            throw AutofixActionError.message("The autofix folder path is invalid.")
        }
        guard let manifestURL = AutofixJSON.relativeURL(base: folderURL, path: "autofix.json") else {
            throw AutofixActionError.message("The autofix manifest path is invalid.")
        }
        let data = try await AutofixActions.fetchData(from: manifestURL)
        guard let manifest = AutofixManifest.parseManifest(data, folderFallback: chosen.folder) else {
            throw AutofixActionError.message("The autofix manifest JSON is invalid.")
        }
        let result = try await AutofixActions.applyManifest(manifest, folderURL: folderURL, entry: entry)
        appliedAutofix = AutofixActions.appliedState(entry: entry)
        statusText = "Applied autofix: \(manifest.title)"
        logActivity("Applied autofix: \(manifest.title)")
        return result
    }

    func removeAppliedAutofix() throws -> [String: Any] {
        guard let entry = AutofixActions.selectedEntry() else { throw AutofixActionError.noGame }
        let result = try AutofixActions.removeAppliedAutofix(entry: entry)
        appliedAutofix = AutofixActions.appliedState(entry: entry)
        if (result["removed"] as? Bool) == true {
            statusText = "Removed autofix; originals restored."
            logActivity("Removed autofix for \(entry.title)")
        }
        return result
    }
}
