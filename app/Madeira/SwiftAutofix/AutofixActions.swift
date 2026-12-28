// SPDX-License-Identifier: GPL-3.0-or-later
// Fork-only native Autofix: commands the T3 thread can run for the selected game,
// plus installing and removing GitHub-hosted autofixes.
//
// All game files stay under Documents/wine/drive_c. Engine, Wine, FEX and DXMT
// files are never touched.

import Foundation
import UIKit
import CryptoKit

enum AutofixActionError: LocalizedError {
    case noGame
    case message(String)

    var errorDescription: String? {
        switch self {
        case .noGame:
            return "Select a game in Settings › Autofix first."
        case .message(let text):
            return text
        }
    }
}

@MainActor
enum AutofixActions {
    static let names: [String] = [
        "get_game_info",
        "get_jit_status",
        "get_logs",
        "screenshot",
        "run_game",
        "stop_game",
        "wait_game",
        "list_files",
        "file_info",
        "search_file",
        "read_file",
        "upload_file",
        "get_config",
        "set_config",
        "get_global_config",
        "set_global_config",
        "refresh_autofixes",
        "list_autofixes",
        "apply_autofix",
        "remove_autofix",
    ]

    static let uploadChunkBytes = 32 * 1024 * 1024

    static let instructions = """
    Available actions (send AUTOFIX_ACTION followed by one JSON object):
      {"action":"get_game_info","arguments":{}}
      {"action":"get_jit_status","arguments":{}}
      {"action":"get_logs","arguments":{"lines":250,"attach":true,"session":"optional session log file name"}}
      {"action":"screenshot","arguments":{"scope":"game"}}
      {"action":"run_game","arguments":{}}
      {"action":"stop_game","arguments":{}}
      {"action":"wait_game","arguments":{"until":"started|window|ended","timeout":20}}
      {"action":"list_files","arguments":{"path":"","depth":2,"limit":500}}
      {"action":"file_info","arguments":{"path":"relative/file.dll"}}
      {"action":"search_file","arguments":{"path":"relative/file.exe","pattern":"75 2D ?? FF","start":0,"length":536870912,"max_results":20}}
      {"action":"read_file","arguments":{"path":"relative/file.dll","offset":0,"length":32768}}
      {"action":"upload_file","arguments":{"path":"relative/file.exe","offset":0,"length":33554432}}
      {"action":"get_config","arguments":{}}
      {"action":"set_config","arguments":{"updates":{"env.X":"1"}}} or {"lines":["env.X = 1"],"mode":"append"} or {"text":"..."}
      {"action":"get_global_config","arguments":{}}
      {"action":"set_global_config","arguments":{"updates":{"env.X":"1"}}}
      {"action":"refresh_autofixes","arguments":{}}
      {"action":"list_autofixes","arguments":{}}
      {"action":"apply_autofix","arguments":{"id":"optional autofix id"}}
      {"action":"remove_autofix","arguments":{}}
    Notes:
    - Read Madeira/autofix/AGENTS.md first: it lists every AutoFix tool, the manifest format and the rules.
    - NEVER change engine/Wine/FEX/DXMT code or files. Always fix the game's own exe/DLL/config so the game is compatible.
    - Game files are under drive_c; path "" is the selected game folder, path "C:\\" is drive_c root.
    - upload_file sends one raw chunk up to 32 MiB as a T3 attachment. Request one chunk per turn and loop offset=next_offset until done=true.
    - Autofixes live in GitHub folder autofix/ (commit and push first). T3 can write/update the autofix there, call refresh_autofixes, apply_autofix to test, then remove_autofix to restore originals. Originals are backed up to drive_c/backups/<GameName>/.
    - Call the finished result an autofix in messages to the user.
    - Screenshots and logs arrive as T3 attachments. Stop the game before applying/removing an autofix.
    - The user sends [MADEIRA_AUTOFIX_START] manually once for a new game. Do not expect or request repeated start messages; keep using AUTOFIX_ACTION/AUTOFIX_TOOL_RESULT in this thread.
    """

    // MARK: Entry

    static func selectedEntry() -> LibraryEntry? {
        let id = AutofixSettings.selectedGameID
        guard let uuid = UUID(uuidString: id) else { return nil }
        return LibraryModel.shared.entries.first { $0.id == uuid }
    }

    static func execute(action: String, arguments: [String: Any]) async throws -> AutofixActionResult {
        let name = action.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch name {
        case "get_game_info", "game_info", "status", "get_status":
            return try gameInfo()
        case "get_jit_status", "jit_status", "check_jit":
            return AutofixActionResult(object: jitStatus())
        case "get_logs", "logs", "read_logs":
            return try await logs(arguments: arguments)
        case "screenshot", "capture_screenshot", "screenshot_game":
            return try screenshot(arguments: arguments)
        case "run_game", "launch_game", "launch":
            return try runGame()
        case "stop_game", "quit_game", "close_game":
            return try stopGame()
        case "wait_game", "wait", "wait_for_game":
            return try await waitGame(arguments: arguments)
        case "list_files", "list_dir", "browse_files", "browse_drive":
            return try listFiles(arguments: arguments)
        case "file_info", "get_file_info", "stat_file", "hash_file":
            return try await fileInfo(arguments: arguments)
        case "search_file", "find_bytes", "search_bytes":
            return try await searchFile(arguments: arguments)
        case "read_file", "read_game_file":
            return try readFile(arguments: arguments)
        case "upload_file", "upload_game_file", "send_file_chunk":
            return try uploadFile(arguments: arguments)
        case "get_config", "get_game_config", "read_config":
            return try getConfig()
        case "set_config", "edit_config", "set_game_config", "edit_game_config":
            return try setConfig(arguments: arguments)
        case "get_global_config", "read_global_config", "get_madeira_config":
            return try getGlobalConfig()
        case "set_global_config", "edit_global_config", "set_madeira_config":
            return try setGlobalConfig(arguments: arguments)
        case "refresh_autofixes", "refresh_autofix", "reload_autofixes":
            let result = try await AutofixCenter.shared.refreshCatalog(force: true)
            return AutofixActionResult(object: result)
        case "list_autofixes", "autofixes", "available_autofixes":
            let result = try await AutofixCenter.shared.listAutofixesForSelected()
            return AutofixActionResult(object: result)
        case "apply_autofix", "install_autofix", "use_autofix":
            let id = AutofixJSON.string(arguments["id"]) ?? AutofixJSON.string(arguments["autofix_id"]) ?? ""
            let result = try await AutofixCenter.shared.applyAutofix(id: id)
            return AutofixActionResult(object: result)
        case "remove_autofix", "uninstall_autofix", "restore_autofix", "restore_originals":
            let result = try AutofixCenter.shared.removeAppliedAutofix()
            return AutofixActionResult(object: result)
        default:
            throw AutofixActionError.message("Unknown Autofix action '\(action)'. Available: \(names.joined(separator: ", "))")
        }
    }

    // MARK: Game and JIT

    private static func entry() throws -> LibraryEntry {
        guard let entry = selectedEntry() else { throw AutofixActionError.noGame }
        return entry
    }

    private static func gameInfo() throws -> AutofixActionResult {
        let entry = try entry()
        let active = LibraryModel.shared.current != nil
        let profile = GameProfile(windowsPath: entry.windowsPath)
        let text = profile.text
        let exeURL = gameExeURL(entry: entry)
        let applied = appliedState(entry: entry)
        var game: [String: Any] = [
            "id": entry.id.uuidString,
            "title": entry.title,
            "windows_path": entry.windowsPath,
            "relative_path": entry.relativePath,
            "bits": entry.bits,
            "folder": exeURL.deletingLastPathComponent().path,
            "exe_exists": FileManager.default.fileExists(atPath: exeURL.path),
            "running": active,
            "this_game_running": active && LibraryModel.shared.activeEntry?.id == entry.id,
            "active_game_title": LibraryModel.shared.activeEntry?.title ?? "",
            "config_lines": GameProfile.parse(text).count,
            "config_text": text,
            "backup_folder": backupRoot(entry: entry).path,
        ]
        if let steam = entry.steamAppID { game["steam_app_id"] = steam }
        if let applied {
            game["applied_autofix"] = ["id": applied.autofixID, "title": applied.title]
        }
        return AutofixActionResult(object: [
            "ok": true,
            "game": game,
            "jit": jitStatus(),
            "available_actions": names,
            "instructions": instructions,
            "autofix_catalog_url": AutofixSettings.catalogURL,
            "autofix_count": AutofixCenter.shared.autofixes.count,
        ])
    }

    static func jitStatus() -> [String: Any] {
        let status = SigningStatus.current
        let coordinator = JITCoordinator.shared
        let attached = isDebuggerAttached()
        let ready = StikJITHelper.ready
        return [
            "known": status.known,
            "flags": Int(status.flags),
            "get_task_allow": status.debuggable,
            "cs_debugged": status.debugged,
            "debugger_attached": attached,
            "jit_ready": ready,
            "resolved_method": coordinator.resolvedMethod.rawValue,
            "coordinator_busy": coordinator.busy,
            "pairing_imported": coordinator.pairingImported,
            "coordinator_status": coordinator.status ?? "",
            "coordinator_error": coordinator.error ?? "",
            "message": ready ? "JIT is attached and ready." : "JIT is not ready yet; Enable JIT before launching the game.",
        ]
    }

    // MARK: Logs and screenshots

    private static func logs(arguments: [String: Any]) async throws -> AutofixActionResult {
        let _ = try entry()
        let wantedLines = max(20, min(1000, AutofixJSON.int(arguments["lines"]) ?? 250))
        let attach = (arguments["attach"] as? Bool) ?? true
        let logURL = LogStore.shared.logURL
        var sourceURL = logURL
        var sourceName = "madeira-log.txt"
        if let requested = AutofixJSON.string(arguments["session"])?.trimmingCharacters(in: .whitespacesAndNewlines), !requested.isEmpty {
            let logsDir = LibraryModel.documents.appendingPathComponent("logs", isDirectory: true)
            let safeName = (requested as NSString).lastPathComponent
            let candidate = logsDir.appendingPathComponent(safeName)
            if FileManager.default.fileExists(atPath: candidate.path) {
                sourceURL = candidate
                sourceName = safeName
            }
        }
        let tail = PrivacyScrub.text(tailText(sourceURL, maxLines: wantedLines))
        var attachments: [AutofixOutgoingAttachment] = []
        var attachedName = ""
        if attach, FileManager.default.fileExists(atPath: sourceURL.path) {
            if let scrubbedURL = try? LogFiles.scrubbedCopy(of: sourceURL),
               let data = try? Data(contentsOf: scrubbedURL), data.count <= 25 << 20 {
                attachments.append(AutofixOutgoingAttachment(name: sourceName, mimeType: "text/plain", data: data))
                attachedName = sourceName
            }
        }
        let sessions = LogFiles.items().sessions.prefix(8).map { item -> [String: Any] in
            let size = (try? FileManager.default.attributesOfItem(atPath: item.url.path)[.size] as? NSNumber)?.int64Value ?? 0
            return ["name": item.url.lastPathComponent, "path": item.url.path, "size": size]
        }
        return AutofixActionResult(object: [
            "ok": true,
            "tail": tail,
            "log_path": sourceURL.path,
            "session_logs": Array(sessions),
            "attached": attachedName,
        ], attachments: attachments)
    }

    private static func tailText(_ url: URL, maxLines: Int) -> String {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return "" }
        defer { try? handle.close() }
        let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value ?? 0
        let start = max(0, size - 1_048_576)
        try? handle.seek(toOffset: UInt64(start))
        let data = (try? handle.read(upToCount: 1_048_576)) ?? Data()
        let text = String(decoding: data, as: UTF8.self)
        return text.split(separator: "\n", omittingEmptySubsequences: false).suffix(maxLines).joined(separator: "\n")
    }

    private static func screenshot(arguments: [String: Any]) throws -> AutofixActionResult {
        let _ = try entry()
        let scope = (AutofixJSON.string(arguments["scope"]) ?? "game").lowercased()
        let running = LibraryModel.shared.current != nil
        if scope == "game", !running {
            throw AutofixActionError.message("The selected game is not running. Use run_game first, then wait_game.")
        }
        let image: UIImage
        if scope == "app" {
            guard let window = keyWindow(), window.bounds.width > 8, window.bounds.height > 8 else {
                throw AutofixActionError.message("Madeira has no visible window to capture yet.")
            }
            let format = UIGraphicsImageRendererFormat()
            format.scale = min(window.screen.scale, max(1, 1800 / max(window.bounds.width, window.bounds.height)))
            format.opaque = true
            image = UIGraphicsImageRenderer(size: window.bounds.size, format: format).image { _ in
                _ = window.drawHierarchy(in: window.bounds, afterScreenUpdates: false)
            }
        } else {
            let host = MetalHostView.shared
            guard let window = host.window, host.bounds.width > 8, host.bounds.height > 8 else {
                throw AutofixActionError.message("The game has no picture to capture yet.")
            }
            let format = UIGraphicsImageRendererFormat()
            format.scale = min(window.screen.scale, max(1, 1800 / max(host.bounds.width, host.bounds.height)))
            format.opaque = true
            var drawn = false
            image = UIGraphicsImageRenderer(size: host.bounds.size, format: format).image { _ in
                drawn = host.drawHierarchy(in: host.bounds, afterScreenUpdates: false)
            }
            if !drawn { throw AutofixActionError.message("The game surface could not be drawn.") }
        }
        guard let data = image.jpegData(compressionQuality: 0.85) else {
            throw AutofixActionError.message("The screenshot could not be encoded.")
        }
        let name = "screenshot-\(scope)-\(Int(Date().timeIntervalSince1970)).jpg"
        AutofixLog.event("screenshot caught: \(name) (\(data.count >> 10) KB)")
        return AutofixActionResult(object: [
            "ok": true, "scope": scope, "width": Int(image.size.width), "height": Int(image.size.height),
            "bytes": data.count, "attachment": name,
        ], attachments: [AutofixOutgoingAttachment(name: name, mimeType: "image/jpeg", data: data)])
    }

    private static func keyWindow() -> UIWindow? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        return scenes.flatMap(\.windows).first(where: { $0.isKeyWindow }) ?? scenes.flatMap(\.windows).first
    }

    // MARK: Launch, stop, wait

    private static func runGame() throws -> AutofixActionResult {
        let entry = try entry()
        if LibraryModel.shared.current != nil {
            let active = LibraryModel.shared.activeEntry?.title ?? "a game"
            throw AutofixActionError.message("\(active) is already running. Stop it first with stop_game.")
        }
        guard let url = URL(string: ShortcutRouter.link(for: entry.windowsPath)) else {
            throw AutofixActionError.message("Could not build Madeira's launch link for this game.")
        }
        AutofixLog.event("run_game requested for \(entry.title)")
        ShortcutRouter.shared.handle(url)
        return AutofixActionResult(object: [
            "ok": true, "launched": true, "title": entry.title,
            "note": "Launch requested. Use wait_game or get_logs before screenshot.",
        ])
    }

    private static func stopGame() throws -> AutofixActionResult {
        guard LibraryModel.shared.current != nil else {
            return AutofixActionResult(object: ["ok": true, "stopped": false, "note": "No game is running."])
        }
        let title = LibraryModel.shared.activeEntry?.title ?? "game"
        LibraryModel.shared.quitToLibrary()
        AutofixLog.event("stop_game requested for \(title)")
        return AutofixActionResult(object: ["ok": true, "stopped": true, "title": title])
    }

    private static func waitGame(arguments: [String: Any]) async throws -> AutofixActionResult {
        let entry = try entry()
        let rawUntil = (AutofixJSON.string(arguments["until"]) ?? "started").lowercased()
        let until: String
        switch rawUntil {
        case "window", "shown", "frames": until = "window"
        case "ended", "exit", "stopped", "stop": until = "ended"
        default: until = "started"
        }
        let timeout = max(1, min(120, AutofixJSON.int(arguments["timeout"]) ?? 20))
        let started = Date()
        let initialFrames = madeira_frame_count()
        let initialLogSize = fileSize(LogStore.shared.logURL)
        var sawRunning = false
        var idlePolls = 0
        var outcome = "timeout"
        var endLine: String?
        let deadline = started.addingTimeInterval(Double(timeout))
        waitLoop: while Date() < deadline {
            let model = LibraryModel.shared
            let running = model.current != nil && model.activeEntry?.id == entry.id
            if running { sawRunning = true }
            let newEnd = gameEndLineSince(offset: initialLogSize, title: entry.title)
            if let newEnd, endLine == nil { endLine = newEnd }
            let idle = model.current == nil && !model.launching && model.preparing == nil
            switch until {
            case "started":
                if running { outcome = "started"; break waitLoop }
                if idle, model.error != nil { outcome = "launch_failed"; break waitLoop }
                if newEnd != nil, !running { outcome = "ended"; break waitLoop }
            case "window":
                if running && (!model.launching || madeira_frame_count() > initialFrames) { outcome = "window"; break waitLoop }
                if idle, model.error != nil { outcome = "launch_failed"; break waitLoop }
                if newEnd != nil, !running { outcome = "ended"; break waitLoop }
            default:
                if sawRunning && !running { outcome = "ended"; break waitLoop }
                if newEnd != nil, !running { outcome = "ended"; break waitLoop }
                if idle, model.error != nil, !sawRunning { outcome = "launch_failed"; break waitLoop }
                if idle, !sawRunning, newEnd == nil {
                    idlePolls += 1
                    if idlePolls >= 2 {
                        if let latest = lastGameEndLine(for: entry.title) {
                            endLine = latest
                            outcome = "already_stopped"
                        } else {
                            outcome = "not_running"
                        }
                        break waitLoop
                    }
                } else {
                    idlePolls = 0
                }
            }
            try? await Task.sleep(nanoseconds: 500_000_000)
        }
        let model = LibraryModel.shared
        let running = model.current != nil && model.activeEntry?.id == entry.id
        let framesNow = madeira_frame_count()
        var endInfo: [String: Any] = [:]
        if let endLine { endInfo = parseGameEnd(endLine, title: entry.title) }
        return AutofixActionResult(object: [
            "ok": true,
            "until": until,
            "outcome": outcome,
            "timed_out": outcome == "timeout",
            "elapsed": Date().timeIntervalSince(started),
            "running": running,
            "selected_game": entry.title,
            "active_game_title": model.activeEntry?.title ?? "",
            "launching": model.launching,
            "preparing": model.preparing != nil,
            "launch_error": model.error ?? "",
            "frames_before": Int(initialFrames),
            "frames_now": Int(framesNow),
            "frames_delta": Int(framesNow) - Int(initialFrames),
            "game_end": endInfo,
            "game_end_line": endLine ?? "",
        ])
    }

    private static func fileSize(_ url: URL) -> UInt64 {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path) else { return 0 }
        return (attrs[.size] as? NSNumber)?.uint64Value ?? 0
    }

    private static func lastGameEndLine(for title: String) -> String? {
        let text = tailText(LogStore.shared.logURL, maxLines: 4000)
        let marker = "[game-end] \(title):"
        return text.components(separatedBy: "\n").reversed().first { $0.contains(marker) }
    }

    private static func gameEndLineSince(offset: UInt64, title: String) -> String? {
        let url = LogStore.shared.logURL
        let size = fileSize(url)
        guard size > offset, let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        let seek = max(offset, size > UInt64(4 << 20) ? size - UInt64(4 << 20) : 0)
        do { try handle.seek(toOffset: seek) } catch { return nil }
        let data = (try? handle.read(upToCount: Int(size - seek))) ?? Data()
        let text = String(decoding: data, as: UTF8.self)
        let marker = "[game-end] \(title):"
        return text.components(separatedBy: "\n").reversed().first { $0.contains(marker) }
    }

    private static func parseGameEnd(_ line: String, title: String) -> [String: Any] {
        var info: [String: Any] = ["line": line]
        let prefix = "[game-end] \(title): "
        guard let range = line.range(of: prefix) else { return info }
        let rest = String(line[range.upperBound...])
        let head = rest.components(separatedBy: " | ").first ?? rest
        let parts = head.components(separatedBy: "; ")
        if let first = parts.first { info["why"] = first }
        if parts.count > 1 { info["exit"] = parts[1] }
        if let detail = parts.dropFirst().first(where: { $0.contains("exit code") || $0.contains("Windows error") }) {
            info["exit_detail"] = detail
        }
        return info
    }

    // MARK: Configs

    private static func getConfig() throws -> AutofixActionResult {
        let entry = try entry()
        let profile = GameProfile(windowsPath: entry.windowsPath)
        let text = profile.text
        return AutofixActionResult(object: [
            "ok": true, "path": profile.url?.path ?? "", "text": text, "values": GameProfile.parse(text),
        ])
    }

    private static func setConfig(arguments: [String: Any]) throws -> AutofixActionResult {
        let entry = try entry()
        let profile = GameProfile(windowsPath: entry.windowsPath)
        let current = profile.text
        let newText = try buildConfigText(arguments: arguments, current: current, actionName: "set_config")
        guard newText.utf8.count <= 64 * 1024 else {
            throw AutofixActionError.message("The config is larger than 64 KB.")
        }
        profile.text = newText
        let normalized = profile.text
        AutofixLog.event("config updated for \(entry.title): \(normalized.utf8.count) bytes")
        return AutofixActionResult(object: [
            "ok": true, "path": profile.url?.path ?? "", "text": normalized, "values": GameProfile.parse(normalized),
        ])
    }

    private static func getGlobalConfig() throws -> AutofixActionResult {
        let _ = try entry()
        guard let url = MadeiraConfig.url else { throw AutofixActionError.message("Madeira's config folder is not available.") }
        let text = MadeiraConfig.readText(url) ?? ""
        return AutofixActionResult(object: [
            "ok": true, "path": url.path, "exists": FileManager.default.fileExists(atPath: url.path),
            "text": text, "values": MadeiraConfig.parse(text),
        ])
    }

    private static func setGlobalConfig(arguments: [String: Any]) throws -> AutofixActionResult {
        let entry = try entry()
        guard let url = MadeiraConfig.url else { throw AutofixActionError.message("Madeira's config folder is not available.") }
        let current = MadeiraConfig.readText(url) ?? ""
        let newText = try buildConfigText(arguments: arguments, current: current, actionName: "set_global_config")
        guard newText.utf8.count <= 256 * 1024 else {
            throw AutofixActionError.message("madeira.cfg would be larger than 256 KB.")
        }
        let backup = backupTextFile(current, entry: entry, name: "madeira-test")
        try newText.write(to: url, atomically: true, encoding: .utf8)
        _ = MadeiraConfig.set("__autofix_noop__", nil)
        let normalized = MadeiraConfig.readText(url) ?? newText
        AutofixLog.event("global config updated for \(entry.title): \(normalized.utf8.count) bytes")
        return AutofixActionResult(object: [
            "ok": true, "path": url.path, "backup": backup ?? "", "text": normalized, "values": MadeiraConfig.parse(normalized),
        ])
    }

    private static func buildConfigText(arguments: [String: Any], current: String, actionName: String) throws -> String {
        var newText: String?
        if let text = arguments["text"] as? String {
            newText = text
        } else if let rawLines = arguments["lines"] as? [Any] {
            let lines = rawLines.compactMap { AutofixJSON.string($0) }
            let mode = (AutofixJSON.string(arguments["mode"]) ?? "append").lowercased()
            if mode == "replace" {
                newText = lines.joined(separator: "\n")
            } else {
                let base = current.trimmingCharacters(in: .whitespacesAndNewlines)
                newText = (base.isEmpty ? "" : base + "\n") + lines.joined(separator: "\n")
            }
        } else if arguments["updates"] != nil || arguments["remove"] != nil {
            var lines = current.components(separatedBy: "\n")
            if let last = lines.last, last.isEmpty { lines.removeLast() }
            let updates = AutofixJSON.dictionary(arguments["updates"])
            for (key, raw) in updates.sorted(by: { $0.key < $1.key }) {
                let value = AutofixJSON.string(raw) ?? ""
                let newLine = "\(key) = \(value)"
                if let index = lines.firstIndex(where: { configLineKey($0) == key }) {
                    lines[index] = newLine
                } else {
                    lines.append(newLine)
                }
            }
            let remove = (arguments["remove"] as? [Any] ?? []).compactMap { AutofixJSON.string($0) }
            if !remove.isEmpty {
                let removeSet = Set(remove)
                lines.removeAll { line in
                    guard let key = configLineKey(line) else { return false }
                    return removeSet.contains(key)
                }
            }
            newText = lines.isEmpty ? "" : lines.joined(separator: "\n")
        } else if let append = arguments["append"] as? String {
            let base = current.trimmingCharacters(in: .whitespacesAndNewlines)
            newText = (base.isEmpty ? "" : base + "\n") + append
        } else {
            throw AutofixActionError.message("\(actionName) needs text, lines, updates/remove, or append.")
        }
        guard let newText else { throw AutofixActionError.message("\(actionName) got no usable text.") }
        return newText
    }

    private static func configLineKey(_ line: String) -> String? {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.hasPrefix("#"), let eq = trimmed.firstIndex(of: "=") else { return nil }
        let key = trimmed[..<eq].trimmingCharacters(in: .whitespaces)
        return key.isEmpty ? nil : key
    }

    // MARK: Filesystem browse and chunks

    /// Normalize the selected game's relativePath (relative to drive_c) into path
    /// components without allowing parent traversal. Hydra games live in nested folders
    /// such as "Hydra/<title>/METAL GEAR SOLID V/mgsvtpp.exe".
    private static func gamePathComponents(_ raw: String) -> [String] {
        let normalized = raw.replacingOccurrences(of: "\\", with: "/")
        return normalized.split(separator: "/").map(String.init).filter { !$0.isEmpty && $0 != "." && $0 != ".." }
    }

    /// Folder containing the selected executable, resolved inside drive_c.
    private static func gameFolderURL(entry: LibraryEntry) -> URL {
        let drive = LibraryModel.drive.standardizedFileURL.resolvingSymlinksInPath()
        let components = gamePathComponents(entry.relativePath)
        let folderComponents = components.dropLast()
        let folder = folderComponents.reduce(drive) { $0.appendingPathComponent($1, isDirectory: true) }
        return folder.standardizedFileURL
    }

    private static func gameExeURL(entry: LibraryEntry) -> URL {
        let folder = gameFolderURL(entry: entry)
        guard let name = gamePathComponents(entry.relativePath).last, !name.isEmpty else { return folder }
        return folder.appendingPathComponent(name).standardizedFileURL
    }

    private static func resolveGameFile(_ raw: String, entry: LibraryEntry, requireExists: Bool = true) throws -> URL {
        var path = raw.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "\\", with: "/")
        guard !path.isEmpty else { throw AutofixActionError.message("No file path was given.") }
        let lower = path.lowercased()
        if lower.hasPrefix("c:/") { path = String(path.dropFirst(3)) }
        if path.hasPrefix("/") { path = String(path.dropFirst()) }
        guard !path.split(separator: "/").contains("..") else {
            throw AutofixActionError.message("The path may not contain '..'.")
        }
        let drive = LibraryModel.drive.standardizedFileURL.resolvingSymlinksInPath()
        let gameFolder = gameFolderURL(entry: entry)
        let candidates = [
            gameFolder.appendingPathComponent(path).standardizedFileURL,
            drive.appendingPathComponent(path).standardizedFileURL,
        ]
        let fm = FileManager.default
        let prefix = drive.path.hasSuffix("/") ? drive.path : drive.path + "/"
        for candidate in candidates {
            let resolved = candidate.resolvingSymlinksInPath()
            guard resolved.path.hasPrefix(prefix) else { continue }
            var isDirectory: ObjCBool = false
            guard fm.fileExists(atPath: resolved.path, isDirectory: &isDirectory), !isDirectory.boolValue else { continue }
            return resolved
        }
        if !requireExists { return candidates[0] }
        throw AutofixActionError.message("File not found under this game's folder or drive_c: \(raw)")
    }

    private static func isSymlink(_ url: URL) -> Bool {
        (try? FileManager.default.destinationOfSymbolicLink(atPath: url.path)) != nil
    }

    private static func normalizeAutofixTargetPath(_ raw: String) throws -> (path: String, explicitRoot: Bool) {
        var path = raw.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "\\", with: "/")
        guard !path.isEmpty else { throw AutofixActionError.message("No file path was given.") }
        let lower = path.lowercased()
        var explicitRoot = false
        if lower == "c:" || lower == "c:/" {
            throw AutofixActionError.message("Autofix target must name a file, not drive_c root.")
        }
        if lower.hasPrefix("c:/") {
            explicitRoot = true
            path = String(path.dropFirst(3))
        } else if path.hasPrefix("/") {
            path = String(path.dropFirst())
        }
        guard !path.isEmpty else { throw AutofixActionError.message("No file path was given.") }
        guard !path.split(separator: "/").contains("..") else {
            throw AutofixActionError.message("The path may not contain '..'.")
        }
        let parts = path.split(separator: "/").map(String.init)
        guard !parts.isEmpty, let safe = AutofixJSON.safeRelativePath(parts.joined(separator: "/")), !safe.isEmpty else {
            throw AutofixActionError.message("Invalid autofix target path: \(raw)")
        }
        return (safe, explicitRoot)
    }

    private static func validateCreateTarget(_ target: URL, drive: URL) throws {
        let fm = FileManager.default
        let prefix = drive.path.hasSuffix("/") ? drive.path : drive.path + "/"
        let targetPath = target.standardizedFileURL.path
        guard targetPath.hasPrefix(prefix), targetPath != drive.path else {
            throw AutofixActionError.message("Autofix create target is outside drive_c: \(target.lastPathComponent)")
        }
        let relative = String(targetPath.dropFirst(prefix.count))
        let parts = relative.split(separator: "/").map(String.init)
        guard !parts.isEmpty else { throw AutofixActionError.message("Autofix create target is invalid.") }
        let relativePath = parts.joined(separator: "/")
        var current = drive
        for (index, part) in parts.enumerated() {
            current.appendPathComponent(part)
            if isSymlink(current) {
                throw AutofixActionError.message("Autofix create path may not use a symbolic link: \(relativePath)")
            }
            var isDir: ObjCBool = false
            let exists = fm.fileExists(atPath: current.path, isDirectory: &isDir)
            if index == parts.count - 1 {
                if exists {
                    if isDir.boolValue {
                        throw AutofixActionError.message("Autofix create target is a directory: \(relativePath)")
                    }
                    throw AutofixActionError.message("Autofix create target already exists: \(relativePath)")
                }
            } else if exists && !isDir.boolValue {
                throw AutofixActionError.message("Autofix create parent is not a directory: \(relativePath)")
            }
        }
        let resolvedParent = target.deletingLastPathComponent().standardizedFileURL.resolvingSymlinksInPath()
        guard resolvedParent.path.hasPrefix(prefix) || resolvedParent.path == drive.path else {
            throw AutofixActionError.message("Autofix create path escapes drive_c: \(relativePath)")
        }
    }

    /// Resolve an autofix file target. Existing files are replaced/edited as before.
    /// A missing target with `source` (or explicit `create: true`) becomes a new file
    /// inside the selected game folder (or drive_c with `C:/...`); create paths reject
    /// `..`, directories and symlinks/symlink escapes.
    private static func resolveAutofixTarget(_ raw: String, entry: LibraryEntry, create: Bool, hasSource: Bool) throws -> (url: URL, isNew: Bool) {
        let normalized = try normalizeAutofixTargetPath(raw)
        let fm = FileManager.default
        let drive = LibraryModel.drive.standardizedFileURL.resolvingSymlinksInPath()
        let gameFolder = gameFolderURL(entry: entry)
        let candidates = normalized.explicitRoot
            ? [drive.appendingPathComponent(normalized.path).standardizedFileURL]
            : [gameFolder.appendingPathComponent(normalized.path).standardizedFileURL,
               drive.appendingPathComponent(normalized.path).standardizedFileURL]
        let prefix = drive.path.hasSuffix("/") ? drive.path : drive.path + "/"
        if create {
            for candidate in candidates {
                var isDir: ObjCBool = false
                if isSymlink(candidate) || fm.fileExists(atPath: candidate.path, isDirectory: &isDir) {
                    throw AutofixActionError.message("Autofix create target already exists: \(normalized.path)")
                }
            }
            let target = candidates[0]
            try validateCreateTarget(target, drive: drive)
            return (target, true)
        }
        for candidate in candidates {
            let resolved = candidate.resolvingSymlinksInPath()
            guard resolved.path.hasPrefix(prefix) else { continue }
            var isDirectory: ObjCBool = false
            guard fm.fileExists(atPath: resolved.path, isDirectory: &isDirectory), !isDirectory.boolValue else { continue }
            return (resolved, false)
        }
        guard hasSource else {
            throw AutofixActionError.message("File not found under this game's folder or drive_c: \(raw)")
        }
        let target = candidates[0]
        try validateCreateTarget(target, drive: drive)
        return (target, true)
    }

    private static func resolveDirectory(_ raw: String, entry: LibraryEntry) throws -> URL {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalized = trimmed.replacingOccurrences(of: "\\", with: "/")
        let lower = normalized.lowercased()
        let drive = LibraryModel.drive.standardizedFileURL.resolvingSymlinksInPath()
        let gameFolder = gameFolderURL(entry: entry).resolvingSymlinksInPath()
        if trimmed.isEmpty || trimmed == "." { return gameFolder }
        var path = normalized
        var explicitRoot = false
        if lower == "c:" || lower == "c:/" || lower == "/" || lower == "drive_c" || lower == "/drive_c" {
            explicitRoot = true
            path = ""
        } else if lower.hasPrefix("c:/") {
            path = String(path.dropFirst(3))
            if path.isEmpty { explicitRoot = true }
        } else if path.hasPrefix("/") {
            path = String(path.dropFirst())
        }
        guard !path.split(separator: "/").contains("..") else {
            throw AutofixActionError.message("The path may not contain '..'.")
        }
        if explicitRoot || path.isEmpty { return drive }
        let fm = FileManager.default
        let prefix = drive.path.hasSuffix("/") ? drive.path : drive.path + "/"
        let candidates = [
            gameFolder.appendingPathComponent(path).standardizedFileURL,
            drive.appendingPathComponent(path).standardizedFileURL,
        ]
        for candidate in candidates {
            let resolved = candidate.resolvingSymlinksInPath()
            guard resolved.path.hasPrefix(prefix), fm.fileExists(atPath: resolved.path) else { continue }
            var isDirectory: ObjCBool = false
            fm.fileExists(atPath: resolved.path, isDirectory: &isDirectory)
            if isDirectory.boolValue { return resolved }
        }
        throw AutofixActionError.message("Folder not found under drive_c: \(raw)")
    }

    private static func listFiles(arguments: [String: Any]) throws -> AutofixActionResult {
        let entry = try entry()
        let raw = AutofixJSON.string(arguments["path"]) ?? ""
        let root = try resolveDirectory(raw, entry: entry)
        let depth = max(1, min(4, AutofixJSON.int(arguments["depth"]) ?? 2))
        let limit = max(1, min(2000, AutofixJSON.int(arguments["limit"]) ?? 500))
        let fm = FileManager.default
        let drive = LibraryModel.drive.standardizedFileURL.resolvingSymlinksInPath()
        let drivePrefix = drive.path.hasSuffix("/") ? drive.path : drive.path + "/"
        let gameFolder = gameFolderURL(entry: entry).resolvingSymlinksInPath()
        var entries: [[String: Any]] = []
        var truncated = false
        var queue: [(url: URL, level: Int)] = [(url: root, level: 0)]
        var queueIndex = 0
        while queueIndex < queue.count && entries.count < limit {
            let current = queue[queueIndex]
            queueIndex += 1
            let children = (try? fm.contentsOfDirectory(at: current.url, includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey], options: [])) ?? []
            for child in children.sorted(by: { $0.lastPathComponent.localizedCaseInsensitiveCompare($1.lastPathComponent) == .orderedAscending }) {
                if entries.count >= limit { truncated = true; break }
                if let _ = try? fm.destinationOfSymbolicLink(atPath: child.path) { continue }
                let values = try? child.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey])
                let isDir = values?.isDirectory ?? false
                let resolved = child.standardizedFileURL.resolvingSymlinksInPath()
                guard resolved.path.hasPrefix(drivePrefix), resolved.path != drive.path else { continue }
                let relative = String(resolved.path.dropFirst(drivePrefix.count))
                let gamePrefix = gameFolder.path.hasSuffix("/") ? gameFolder.path : gameFolder.path + "/"
                var item: [String: Any] = [
                    "name": child.lastPathComponent,
                    "relative_path": relative,
                    "windows_path": "C:\\" + relative.replacingOccurrences(of: "/", with: "\\"),
                    "is_directory": isDir,
                    "size": Int64(values?.fileSize ?? 0),
                ]
                if resolved.path.hasPrefix(gamePrefix) {
                    item["game_relative_path"] = String(resolved.path.dropFirst(gamePrefix.count))
                } else if resolved.path == gameFolder.path {
                    item["game_relative_path"] = "."
                }
                if !isDir { item["extension"] = child.pathExtension.lowercased() }
                entries.append(item)
                if isDir && current.level + 1 < depth {
                    queue.append((url: resolved, level: current.level + 1))
                }
            }
        }
        if queueIndex < queue.count || entries.count >= limit { truncated = true }
        return AutofixActionResult(object: [
            "ok": true,
            "root": root.path,
            "depth": depth,
            "limit": limit,
            "count": entries.count,
            "truncated": truncated,
            "entries": entries,
            "note": "Use path \"C:\\\" for drive_c root; path \"\" or \".\" is the selected game folder.",
        ])
    }

    private static func driveRelativePath(_ url: URL) -> String {
        let drive = LibraryModel.drive.standardizedFileURL.resolvingSymlinksInPath()
        let prefix = drive.path.hasSuffix("/") ? drive.path : drive.path + "/"
        let resolved = url.standardizedFileURL.resolvingSymlinksInPath()
        if resolved.path.hasPrefix(prefix) { return String(resolved.path.dropFirst(prefix.count)) }
        return url.lastPathComponent
    }

    private static func readFile(arguments: [String: Any]) throws -> AutofixActionResult {
        let entry = try entry()
        guard let raw = AutofixJSON.string(arguments["path"]) else {
            throw AutofixActionError.message("read_file needs a path.")
        }
        let url = try resolveGameFile(raw, entry: entry)
        let size = fileSize(url)
        let offset = max(0, AutofixJSON.int(arguments["offset"]) ?? 0)
        let length = max(1, min(32_768, AutofixJSON.int(arguments["length"]) ?? 16_384))
        if UInt64(offset) >= size {
            return AutofixActionResult(object: [
                "ok": true, "path": url.path, "size": Int64(size), "offset": offset, "length": 0, "sha256": "", "base64": "",
            ])
        }
        let toRead = Int(min(UInt64(length), size - UInt64(offset)))
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        try handle.seek(toOffset: UInt64(offset))
        let data = try handle.read(upToCount: toRead) ?? Data()
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        return AutofixActionResult(object: [
            "ok": true, "path": url.path, "size": Int64(size), "offset": offset, "length": data.count,
            "sha256": digest, "base64": data.base64EncodedString(),
        ])
    }

    private static func uploadFile(arguments: [String: Any]) throws -> AutofixActionResult {
        let entry = try entry()
        guard let raw = AutofixJSON.string(arguments["path"]) else {
            throw AutofixActionError.message("upload_file needs a path.")
        }
        let url = try resolveGameFile(raw, entry: entry)
        let size = fileSize(url)
        let offset = max(0, AutofixJSON.int(arguments["offset"]) ?? 0)
        let requested = AutofixJSON.int(arguments["length"]) ?? uploadChunkBytes
        let length = max(1, min(uploadChunkBytes, requested))
        if UInt64(offset) >= size {
            return AutofixActionResult(object: [
                "ok": true, "path": url.path, "size": Int64(size), "offset": offset,
                "length": 0, "next_offset": offset, "done": true, "sha256": "", "attachment": "",
            ])
        }
        let toRead = Int(min(UInt64(length), size - UInt64(offset)))
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        try handle.seek(toOffset: UInt64(offset))
        let data = try handle.read(upToCount: toRead) ?? Data()
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let safeName = url.lastPathComponent.replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: ":", with: "_")
        let attachmentName = "\(safeName).\(String(format: "%08d", offset)).part"
        let next = offset + data.count
        let done = UInt64(next) >= size
        AutofixLog.event("upload_file chunk \(safeName) offset=\(offset) bytes=\(data.count) done=\(done)")
        return AutofixActionResult(object: [
            "ok": true, "path": url.path, "size": Int64(size), "offset": offset, "length": data.count,
            "next_offset": next, "done": done, "sha256": digest, "attachment": attachmentName,
            "chunk_limit": uploadChunkBytes,
            "note": done ? "Last chunk." : "Request the next chunk with offset=\(next).",
        ], attachments: [AutofixOutgoingAttachment(name: attachmentName, mimeType: "application/octet-stream", data: data)])
    }

    private static func fileInfo(arguments: [String: Any]) async throws -> AutofixActionResult {
        let entry = try entry()
        guard let raw = AutofixJSON.string(arguments["path"]) else {
            throw AutofixActionError.message("file_info needs a path.")
        }
        let url = try resolveGameFile(raw, entry: entry)
        let fm = FileManager.default
        let attrs = try fm.attributesOfItem(atPath: url.path)
        let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hash = SHA256()
        while true {
            let chunk = try handle.read(upToCount: 1 << 20) ?? Data()
            if chunk.isEmpty { break }
            hash.update(data: chunk)
            await Task.yield()
        }
        let digest = hash.finalize().map { String(format: "%02x", $0) }.joined()
        let headLen = Int(min(UInt64(64), UInt64(max(0, size))))
        let headHandle = try FileHandle(forReadingFrom: url)
        let head = (try? headHandle.read(upToCount: headLen)) ?? Data()
        try? headHandle.close()
        let modified = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let permissions = (attrs[.posixPermissions] as? NSNumber)?.intValue ?? 0
        return AutofixActionResult(object: [
            "ok": true, "path": url.path, "relative_path": driveRelativePath(url), "name": url.lastPathComponent,
            "size": size, "sha256": digest, "modified_at": modified,
            "readable": fm.isReadableFile(atPath: url.path), "writable": fm.isWritableFile(atPath: url.path),
            "posix_permissions": String(format: "%o", permissions),
            "head_hex": head.map { String(format: "%02x", $0) }.joined(),
        ])
    }

    private static func searchFile(arguments: [String: Any]) async throws -> AutofixActionResult {
        let entry = try entry()
        guard let raw = AutofixJSON.string(arguments["path"]) else {
            throw AutofixActionError.message("search_file needs a path.")
        }
        guard let patternRaw = AutofixJSON.string(arguments["pattern"]) else {
            throw AutofixActionError.message("search_file needs a hex pattern.")
        }
        let url = try resolveGameFile(raw, entry: entry)
        let size = fileSize(url)
        let pattern = try parseHexPattern(patternRaw)
        let start = max(0, AutofixJSON.int(arguments["start"]) ?? 0)
        guard UInt64(start) < size else {
            return AutofixActionResult(object: [
                "ok": true, "path": url.path, "size": Int64(size), "start": start,
                "scanned": 0, "count": 0, "matches": [], "truncated": false,
            ])
        }
        let requested = max(1, AutofixJSON.int(arguments["length"]) ?? 512 * 1024 * 1024)
        let scanLength = min(requested, 1024 * 1024 * 1024)
        let scanEnd = min(size, UInt64(start) + UInt64(scanLength))
        let maxResults = max(1, min(100, AutofixJSON.int(arguments["max_results"]) ?? 20))
        let chunkSize = 4 * 1024 * 1024
        let overlap = pattern.count - 1
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var pos = UInt64(start)
        var scanned: UInt64 = 0
        var matches: [[String: Any]] = []
        var stop = false
        while pos < scanEnd && matches.count < maxResults && !stop {
            let readLen = Int(min(UInt64(chunkSize), scanEnd - pos))
            try handle.seek(toOffset: pos)
            let data = try handle.read(upToCount: readLen) ?? Data()
            if data.isEmpty { break }
            scanned += UInt64(data.count)
            let bytes = [UInt8](data)
            if bytes.count >= pattern.count {
                let last = bytes.count - pattern.count
                var i = 0
                while i <= last {
                    var ok = true
                    for j in 0..<pattern.count {
                        if let want = pattern[j], want != bytes[i + j] { ok = false; break }
                    }
                    if ok {
                        let off = pos + UInt64(i)
                        matches.append([
                            "offset": Int(off),
                            "offset_hex": "0x" + String(off, radix: 16),
                            "file_offset": "0x" + String(off, radix: 16),
                        ])
                        if matches.count >= maxResults { stop = true; break }
                    }
                    i += 1
                }
            }
            if stop { break }
            let step = data.count > overlap ? UInt64(data.count - overlap) : UInt64(data.count)
            pos += max(1, step)
            await Task.yield()
        }
        let truncated = matches.count >= maxResults || pos < scanEnd
        return AutofixActionResult(object: [
            "ok": true, "path": url.path, "size": Int64(size), "start": start,
            "scanned": scanned, "count": matches.count, "matches": matches,
            "max_results": maxResults, "truncated": truncated,
        ])
    }

    private static func parseHexPattern(_ raw: String) throws -> [UInt8?] {
        let normalized = raw.lowercased().replacingOccurrences(of: ",", with: " ").replacingOccurrences(of: "0x", with: "")
        let tokens = normalized.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard !tokens.isEmpty else { throw AutofixActionError.message("The hex pattern is empty.") }
        var out: [UInt8?] = []
        for token in tokens {
            if token == "??" || token == "?" || token == "**" {
                out.append(nil)
                continue
            }
            if token.count == 2, let byte = UInt8(token, radix: 16) {
                out.append(byte)
                continue
            }
            if token.count > 2, token.count % 2 == 0, token.allSatisfy({ $0.isHexDigit }) {
                var index = token.startIndex
                while index < token.endIndex {
                    let next = token.index(index, offsetBy: 2)
                    guard let byte = UInt8(token[index..<next], radix: 16) else {
                        throw AutofixActionError.message("Invalid hex pattern token '\(token)'.")
                    }
                    out.append(byte)
                    index = next
                }
                continue
            }
            throw AutofixActionError.message("Invalid hex pattern token '\(token)'. Use bytes like 75 2D ?? FF.")
        }
        guard out.count <= 512 else { throw AutofixActionError.message("The hex pattern is too long (max 512 bytes).") }
        return out
    }

    // MARK: Backup folder and autofix install

    static func safeGameName(_ raw: String) -> String {
        let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "\\", with: "_")
            .replacingOccurrences(of: ":", with: "_")
        return cleaned.isEmpty ? "game" : cleaned
    }

    static func backupRoot(entry: LibraryEntry) -> URL {
        LibraryModel.drive.appendingPathComponent("backups", isDirectory: true)
            .appendingPathComponent(safeGameName(entry.title), isDirectory: true)
    }

    static func appliedStateURL(entry: LibraryEntry) -> URL {
        backupRoot(entry: entry).appendingPathComponent("applied.json")
    }

    static func appliedState(entry: LibraryEntry) -> AutofixAppliedState? {
        guard let data = try? Data(contentsOf: appliedStateURL(entry: entry)) else { return nil }
        return try? JSONDecoder().decode(AutofixAppliedState.self, from: data)
    }

    // MARK: Portable applied-state paths

    /// Resolve a stored drive-relative path (or a legacy absolute path containing
    /// `/drive_c/`) against the current container's drive_c. This keeps applied.json
    /// valid after reinstall/container UUID changes.
    private static func resolvePortableDriveTarget(_ raw: String, entry: LibraryEntry) -> URL? {
        let drive = LibraryModel.drive.standardizedFileURL.resolvingSymlinksInPath()
        let prefix = drive.path.hasSuffix("/") ? drive.path : drive.path + "/"
        var path = raw.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "\\", with: "/")
        guard !path.isEmpty else { return nil }
        let lower = path.lowercased()
        if path.hasPrefix("/") {
            guard let range = path.range(of: "/drive_c/") else { return nil }
            path = String(path[range.upperBound...])
        } else if lower.hasPrefix("c:/") {
            path = String(path.dropFirst(3))
        }
        guard let safe = AutofixJSON.safeRelativePath(path), !safe.isEmpty,
              let url = AutofixJSON.relativeURL(base: drive, path: safe)?.standardizedFileURL else { return nil }
        guard url.path.hasPrefix(prefix), url.path != drive.path else { return nil }
        return url
    }

    private static func resolveAppliedTarget(_ applied: AutofixAppliedEntry, entry: LibraryEntry) -> URL? {
        let fm = FileManager.default
        switch applied.kind {
        case "game_config":
            // Portable entries store entry.windowsPath as their key; resolve the
            // current container's hashed Application Support config path.
            if let url = GameProfile(windowsPath: entry.windowsPath).url { return url }
            if applied.target.hasPrefix("/"), fm.fileExists(atPath: applied.target) {
                return URL(fileURLWithPath: applied.target)
            }
            return nil
        case "global_config":
            if let url = MadeiraConfig.url { return url }
            if applied.target.hasPrefix("/"), fm.fileExists(atPath: applied.target) {
                return URL(fileURLWithPath: applied.target)
            }
            return nil
        default:
            if let url = resolvePortableDriveTarget(applied.target, entry: entry) { return url }
            if applied.target.hasPrefix("/") {
                let legacy = URL(fileURLWithPath: applied.target)
                if fm.fileExists(atPath: legacy.path) || isSymlink(legacy) { return legacy }
            }
            return nil
        }
    }

    /// Convert a stored backup path (relative to backupRoot, or a legacy absolute
    /// path from an older container) into a path under the current backupRoot.
    private static func backupRelativePath(_ raw: String) -> String? {
        let normalized = raw.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "\\", with: "/")
        guard !normalized.isEmpty else { return nil }
        if normalized.hasPrefix("/") {
            if let range = normalized.range(of: "/backups/") {
                let tail = String(normalized[range.upperBound...])
                let parts = tail.split(separator: "/").map(String.init)
                let relativeParts = parts.count > 1 ? Array(parts.dropFirst()) : parts
                return relativeParts.isEmpty ? nil : relativeParts.joined(separator: "/")
            }
            return URL(fileURLWithPath: normalized).lastPathComponent
        }
        if normalized.lowercased().hasPrefix("c:/") {
            let tail = String(normalized.dropFirst(3))
            if let range = tail.range(of: "backups/") {
                let after = String(tail[range.upperBound...])
                let parts = after.split(separator: "/").map(String.init)
                let relativeParts = parts.count > 1 ? Array(parts.dropFirst()) : parts
                return relativeParts.isEmpty ? nil : relativeParts.joined(separator: "/")
            }
        }
        return normalized
    }

    private static func resolveAppliedBackup(_ applied: AutofixAppliedEntry, entry: LibraryEntry) -> URL? {
        let fm = FileManager.default
        let root = backupRoot(entry: entry).standardizedFileURL
        let raw = applied.backup
        var mapped: URL?
        if let relative = backupRelativePath(raw), let safe = AutofixJSON.safeRelativePath(relative), !safe.isEmpty {
            mapped = AutofixJSON.relativeURL(base: root, path: safe)?.standardizedFileURL
        }
        if let mapped, fm.fileExists(atPath: mapped.path) { return mapped }
        // Legacy absolute backup that still exists in the current container.
        if raw.hasPrefix("/") {
            let old = URL(fileURLWithPath: raw)
            if fm.fileExists(atPath: old.path) { return old }
        }
        return mapped
    }

    private static func rollbackAppliedEntries(_ entries: [AutofixAppliedEntry], entry: LibraryEntry) {
        let fm = FileManager.default
        for applied in entries.reversed() {
            guard let target = resolveAppliedTarget(applied, entry: entry) else { continue }
            if applied.kind == "created" {
                if fm.fileExists(atPath: target.path) || isSymlink(target) {
                    try? fm.removeItem(at: target)
                }
            } else if applied.kind == "file" || applied.kind == "game_config" {
                guard let backup = resolveAppliedBackup(applied, entry: entry), fm.fileExists(atPath: backup.path) else { continue }
                try? replaceFile(target: target, with: backup)
            } else if applied.kind == "global_config" {
                guard let backup = resolveAppliedBackup(applied, entry: entry), let data = try? Data(contentsOf: backup) else { continue }
                try? data.write(to: target, options: .atomic)
                _ = MadeiraConfig.set("__autofix_noop__", nil)
            }
        }
    }

    private static func backupTextFile(_ text: String, entry: LibraryEntry, name: String) -> String? {
        let root = backupRoot(entry: entry)
        do {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let safe = name.replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: ":", with: "_")
            let url = root.appendingPathComponent("\(safe)-\(Int(Date().timeIntervalSince1970)).cfg")
            try text.write(to: url, atomically: true, encoding: .utf8)
            return url.path
        } catch {
            return nil
        }
    }

    static func fetchData(from url: URL) async throws -> Data {
        var target = url
        if url.host?.lowercased() == "raw.githubusercontent.com",
           var components = URLComponents(url: url, resolvingAgainstBaseURL: false) {
            components.queryItems = [URLQueryItem(name: "t", value: String(Int(Date().timeIntervalSince1970)))]
            target = components.url ?? url
        }
        var request = URLRequest(url: target)
        request.timeoutInterval = 60
        request.setValue("MadeiraAutofix/1.0", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            throw AutofixActionError.message("Autofix download failed (HTTP \(code)): \(url.lastPathComponent)")
        }
        return data
    }

    static func fetchCatalog() async throws -> [AutofixCatalogEntry] {
        guard let url = URL(string: AutofixSettings.catalogURL),
              let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme), url.host != nil else {
            throw AutofixActionError.message("The Autofix catalog URL is not valid.")
        }
        let data = try await fetchData(from: url)
        guard let entries = AutofixManifest.parseCatalog(data) else {
            throw AutofixActionError.message("The Autofix catalog JSON is not valid.")
        }
        return entries
    }

    static func catalogBaseURL() throws -> URL {
        guard let url = URL(string: AutofixSettings.catalogURL) else {
            throw AutofixActionError.message("The Autofix catalog URL is not valid.")
        }
        return url.deletingLastPathComponent()
    }

    static func gameMatches(steamAppID: Int?, exe: String?, title: String?, game: String?, entry: LibraryEntry) -> Bool {
        let selectedExe = (gamePathComponents(entry.relativePath).last ?? "").lowercased()
        var matched = false
        if let wantedSteam = steamAppID, wantedSteam > 0 {
            if let haveSteam = entry.steamAppID {
                if haveSteam != wantedSteam { return false }
                matched = true
            }
        }
        if let exe, !exe.isEmpty {
            let wantedExe = (exe.replacingOccurrences(of: "\\", with: "/") as NSString).lastPathComponent.lowercased()
            if !wantedExe.isEmpty {
                if selectedExe != wantedExe { return false }
                matched = true
            }
        }
        if matched { return true }
        if let game, !game.isEmpty, entry.title.localizedCaseInsensitiveContains(game) { return true }
        if let title, !title.isEmpty, entry.title.localizedCaseInsensitiveContains(title) { return true }
        return false
    }

    static func ensureStoppedForFileChange(_ entry: LibraryEntry) throws {
        let model = LibraryModel.shared
        if model.current != nil && model.activeEntry?.id == entry.id {
            throw AutofixActionError.message("The selected game is running. Call stop_game before applying or removing an autofix.")
        }
    }

    private static func ensureWritable(_ url: URL) throws {
        let fm = FileManager.default
        if !fm.isWritableFile(atPath: url.path) {
            try? fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path)
        }
        guard fm.isWritableFile(atPath: url.path) else {
            throw AutofixActionError.message("The file is not writable inside Madeira's sandbox: \(url.path)")
        }
    }

    private static func replaceFile(target: URL, with source: URL) throws {
        let fm = FileManager.default
        let dir = target.deletingLastPathComponent()
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let temp = dir.appendingPathComponent(".autofix-restore-\(UUID().uuidString).tmp")
        try fm.copyItem(at: source, to: temp)
        do {
            if fm.fileExists(atPath: target.path) {
                _ = try fm.replaceItemAt(target, withItemAt: temp)
            } else {
                try fm.moveItem(at: temp, to: target)
            }
        } catch {
            try? fm.removeItem(at: temp)
            throw error
        }
    }

    private static func createNewFile(target: URL, with source: URL) throws {
        let fm = FileManager.default
        let dir = target.deletingLastPathComponent()
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let temp = dir.appendingPathComponent(".autofix-create-\(UUID().uuidString).tmp")
        try fm.copyItem(at: source, to: temp)
        do {
            try fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: temp.path)
            if isSymlink(target) || fm.fileExists(atPath: target.path) {
                throw AutofixActionError.message("Autofix create target already exists: \(target.lastPathComponent)")
            }
            try fm.moveItem(at: temp, to: target)
            try? fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: target.path)
        } catch {
            try? fm.removeItem(at: temp)
            throw error
        }
    }

    private static func sha256File(_ url: URL) async throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hash = SHA256()
        while true {
            let chunk = try handle.read(upToCount: 1 << 20) ?? Data()
            if chunk.isEmpty { break }
            hash.update(data: chunk)
            await Task.yield()
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static func hexData(_ raw: String) -> Data? {
        let clean = raw.lowercased()
            .replacingOccurrences(of: "0x", with: "")
            .filter { !$0.isWhitespace && $0 != "," && $0 != ":" }
        guard clean.count % 2 == 0, !clean.isEmpty else { return nil }
        var data = Data(capacity: clean.count / 2)
        var index = clean.startIndex
        while index < clean.endIndex {
            let next = clean.index(index, offsetBy: 2)
            guard let byte = UInt8(clean[index..<next], radix: 16) else { return nil }
            data.append(byte)
            index = next
        }
        return data
    }

    private static func applyEdits(target: URL, edits: [AutofixEditSpec]) throws {
        let fm = FileManager.default
        let attrs = try fm.attributesOfItem(atPath: target.path)
        let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        for edit in edits {
            guard edit.offset >= 0, let expect = hexData(edit.expect), !expect.isEmpty,
                  let replace = hexData(edit.replace), replace.count == expect.count else {
                throw AutofixActionError.message("Invalid byte edit in autofix.")
            }
            guard Int64(edit.offset) + Int64(expect.count) <= size else {
                throw AutofixActionError.message("Autofix edit is past the end of \(target.lastPathComponent).")
            }
            let readHandle = try FileHandle(forReadingFrom: target)
            try readHandle.seek(toOffset: UInt64(edit.offset))
            let current = try readHandle.read(upToCount: expect.count) ?? Data()
            try? readHandle.close()
            guard current == expect else {
                throw AutofixActionError.message("Autofix expected bytes do not match in \(target.lastPathComponent) at \(edit.offset).")
            }
        }
        try ensureWritable(target)
        for edit in edits {
            guard let replace = hexData(edit.replace) else { throw AutofixActionError.message("Invalid replacement in autofix.") }
            let handle = try FileHandle(forWritingTo: target)
            defer { try? handle.close() }
            try handle.seek(toOffset: UInt64(edit.offset))
            try handle.write(contentsOf: replace)
            try handle.synchronize()
        }
    }

    static func applyManifest(_ manifest: AutofixManifest, folderURL: URL, entry: LibraryEntry) async throws -> [String: Any] {
        guard gameMatches(steamAppID: manifest.steamAppID, exe: manifest.exe, title: manifest.title, game: manifest.game, entry: entry) else {
            throw AutofixActionError.message("This autofix does not match the selected game.")
        }
        try ensureStoppedForFileChange(entry)
        if let existing = appliedState(entry: entry) {
            throw AutofixActionError.message("Autofix \(existing.title) is already applied. Remove it first.")
        }
        let fm = FileManager.default
        let backupRootURL = backupRoot(entry: entry)
        try fm.createDirectory(at: backupRootURL, withIntermediateDirectories: true)
        let tempRoot = fm.temporaryDirectory.appendingPathComponent("madeira-autofix-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempRoot) }

        struct PreparedFile {
            let spec: AutofixFileSpec
            let target: URL
            let sourceTemp: URL?
            let isNew: Bool
        }
        var prepared: [PreparedFile] = []
        var seenTargets = Set<String>()
        for (index, spec) in manifest.files.enumerated() {
            let resolved = try resolveAutofixTarget(spec.path, entry: entry, create: spec.create, hasSource: spec.source != nil)
            let target = resolved.url
            let isNew = resolved.isNew
            let targetKey = target.standardizedFileURL.path
            guard seenTargets.insert(targetKey).inserted else {
                throw AutofixActionError.message("Autofix lists the same target file more than once: \(spec.path).")
            }
            if isNew {
                guard spec.source != nil else {
                    throw AutofixActionError.message("Autofix creates \(spec.path) without a source file.")
                }
                guard spec.edits.isEmpty else {
                    throw AutofixActionError.message("New autofix file \(spec.path) cannot use byte edits; use source.")
                }
            }
            var sourceTemp: URL?
            if let source = spec.source {
                guard let sourceURL = AutofixJSON.relativeURL(base: folderURL, path: source) else {
                    throw AutofixActionError.message("Invalid autofix source path: \(source)")
                }
                let folderPrefix = folderURL.path.hasSuffix("/") ? folderURL.path : folderURL.path + "/"
                guard sourceURL.path.hasPrefix(folderPrefix) else {
                    throw AutofixActionError.message("Autofix source must stay inside the autofix folder: \(source)")
                }
                let data = try await fetchData(from: sourceURL)
                let tempURL = tempRoot.appendingPathComponent("file-\(index)")
                try data.write(to: tempURL, options: .atomic)
                if let wanted = spec.expectedResultSHA256, !wanted.isEmpty {
                    let actual = try await sha256File(tempURL)
                    guard actual == wanted else {
                        throw AutofixActionError.message("Autofix replacement file hash mismatch for \(spec.path).")
                    }
                }
                sourceTemp = tempURL
            }
            prepared.append(PreparedFile(spec: spec, target: target, sourceTemp: sourceTemp, isNew: isNew))
        }

        // Validate original hashes/edits before touching anything.
        for item in prepared {
            let spec = item.spec
            if item.isNew {
                if let wanted = spec.expectedOriginalSHA256, !wanted.isEmpty {
                    throw AutofixActionError.message("New autofix file \(spec.path) cannot specify expected_original_sha256.")
                }
                guard item.sourceTemp != nil else {
                    throw AutofixActionError.message("Autofix creates \(spec.path) without a source file.")
                }
                continue
            }
            let originalHash = try await sha256File(item.target)
            if let wanted = spec.expectedOriginalSHA256, !wanted.isEmpty {
                guard originalHash == wanted else {
                    throw AutofixActionError.message("Original file hash mismatch for \(spec.path). This autofix is for another game version.")
                }
            }
            if !spec.edits.isEmpty {
                let size = fileSize(item.target)
                for edit in spec.edits {
                    guard edit.offset >= 0, let expect = hexData(edit.expect), !expect.isEmpty else {
                        throw AutofixActionError.message("Invalid byte edit in autofix for \(spec.path).")
                    }
                    guard UInt64(edit.offset) + UInt64(expect.count) <= size else {
                        throw AutofixActionError.message("Autofix edit is past the end of \(spec.path).")
                    }
                    let handle = try FileHandle(forReadingFrom: item.target)
                    try handle.seek(toOffset: UInt64(edit.offset))
                    let current = try handle.read(upToCount: expect.count) ?? Data()
                    try? handle.close()
                    guard current == expect else {
                        throw AutofixActionError.message("Autofix expected bytes do not match in \(spec.path) at \(edit.offset).")
                    }
                }
            }
        }

        var appliedEntries: [AutofixAppliedEntry] = []
        var configBefore = ""
        var configURL: URL?
        let profile = GameProfile(windowsPath: entry.windowsPath)
        if !manifest.configLines.isEmpty {
            configBefore = profile.text
            configURL = profile.url
        }
        var globalBefore = ""
        var globalURL: URL?
        if !manifest.globalConfigLines.isEmpty {
            globalURL = MadeiraConfig.url
            globalBefore = globalURL.flatMap { MadeiraConfig.readText($0) } ?? ""
        }

        do {
            for item in prepared {
                if item.isNew {
                    guard let sourceTemp = item.sourceTemp else {
                        throw AutofixActionError.message("Autofix creates \(item.spec.path) without a source file.")
                    }
                    try createNewFile(target: item.target, with: sourceTemp)
                    appliedEntries.append(AutofixAppliedEntry(kind: "created", target: driveRelativePath(item.target), backup: ""))
                } else {
                    let relativeTarget = driveRelativePath(item.target)
                    guard let backupURL = AutofixJSON.relativeURL(base: backupRootURL, path: relativeTarget) else {
                        throw AutofixActionError.message("Invalid backup path for \(item.target.lastPathComponent).")
                    }
                    try fm.createDirectory(at: backupURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                    if !fm.fileExists(atPath: backupURL.path) {
                        try fm.copyItem(at: item.target, to: backupURL)
                    }
                    appliedEntries.append(AutofixAppliedEntry(kind: "file", target: relativeTarget, backup: relativeTarget))
                    if let sourceTemp = item.sourceTemp {
                        try replaceFile(target: item.target, with: sourceTemp)
                    } else {
                        try applyEdits(target: item.target, edits: item.spec.edits)
                    }
                }
                let after = try await sha256File(item.target)
                if let wanted = item.spec.expectedResultSHA256, !wanted.isEmpty, after != wanted {
                    throw AutofixActionError.message("Autofix result hash mismatch for \(item.spec.path).")
                }
            }
            if !manifest.configLines.isEmpty, let url = configURL {
                let backup = backupRootURL.appendingPathComponent("game-config.cfg")
                if !fm.fileExists(atPath: backup.path) { try configBefore.write(to: backup, atomically: true, encoding: .utf8) }
                appliedEntries.append(AutofixAppliedEntry(kind: "game_config", target: entry.windowsPath, backup: "game-config.cfg"))
                var text = configBefore
                for line in manifest.configLines where !text.components(separatedBy: "\n").contains(line) {
                    let base = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    text = (base.isEmpty ? "" : base + "\n") + line + "\n"
                }
                profile.text = text
            }
            if !manifest.globalConfigLines.isEmpty, let url = globalURL {
                let backup = backupRootURL.appendingPathComponent("global-madeira.cfg")
                if !fm.fileExists(atPath: backup.path) { try globalBefore.write(to: backup, atomically: true, encoding: .utf8) }
                appliedEntries.append(AutofixAppliedEntry(kind: "global_config", target: "global_config", backup: "global-madeira.cfg"))
                var text = globalBefore
                for line in manifest.globalConfigLines {
                    guard let eq = line.firstIndex(of: "=") else { continue }
                    let key = line[..<eq].trimmingCharacters(in: .whitespaces)
                    let value = line[line.index(after: eq)...].trimmingCharacters(in: .whitespaces)
                    guard !key.isEmpty else { continue }
                    if !text.components(separatedBy: "\n").contains(where: { $0.trimmingCharacters(in: .whitespaces).hasPrefix(key + " =") || $0.trimmingCharacters(in: .whitespaces).hasPrefix(key + "=") }) {
                        _ = MadeiraConfig.set(key, value)
                        text = MadeiraConfig.readText(url) ?? text
                    }
                }
            }
        } catch {
            rollbackAppliedEntries(appliedEntries, entry: entry)
            throw error
        }

        let state = AutofixAppliedState(autofixID: manifest.id, title: manifest.title, gameID: entry.id.uuidString, gameTitle: entry.title, appliedAt: Date().timeIntervalSince1970, entries: appliedEntries)
        do {
            let data = try JSONEncoder().encode(state)
            try data.write(to: appliedStateURL(entry: entry), options: .atomic)
        } catch {
            rollbackAppliedEntries(appliedEntries, entry: entry)
            throw error
        }
        AutofixLog.event("applied autofix \(manifest.id) to \(entry.title): \(appliedEntries.count) item(s)")
        return [
            "ok": true,
            "autofix_id": manifest.id,
            "title": manifest.title,
            "game": entry.title,
            "backup_folder": backupRootURL.path,
            "files": appliedEntries.filter { $0.kind == "file" || $0.kind == "created" }.map { $0.target },
            "created_files": appliedEntries.filter { $0.kind == "created" }.map { $0.target },
            "config_changed": manifest.configLines.count > 0,
            "global_config_changed": manifest.globalConfigLines.count > 0,
            "note": "Autofix applied. Originals are backed up in drive_c/backups/\(safeGameName(entry.title)); created files are deleted by Remove autofix.",
        ]
    }

    static func removeAppliedAutofix(entry: LibraryEntry) throws -> [String: Any] {
        try ensureStoppedForFileChange(entry)
        guard let state = appliedState(entry: entry) else {
            return ["ok": true, "removed": false, "note": "No autofix is applied for this game."]
        }
        let fm = FileManager.default
        var restored: [String] = []
        var deleted: [String] = []
        for applied in state.entries.reversed() {
            guard let target = resolveAppliedTarget(applied, entry: entry) else {
                throw AutofixActionError.message("Cannot resolve target for \(applied.kind) entry: \(applied.target).")
            }
            if applied.kind == "created" {
                if fm.fileExists(atPath: target.path) || isSymlink(target) {
                    try? fm.removeItem(at: target)
                    deleted.append(target.path)
                }
                continue
            }
            guard let backup = resolveAppliedBackup(applied, entry: entry), fm.fileExists(atPath: backup.path) else {
                throw AutofixActionError.message("Backup is missing for \(target.path); cannot restore originals.")
            }
            if applied.kind == "global_config" {
                if let data = try? Data(contentsOf: backup) {
                    try data.write(to: target, options: .atomic)
                    _ = MadeiraConfig.set("__autofix_noop__", nil)
                    restored.append(target.path)
                }
            } else {
                try replaceFile(target: target, with: backup)
                restored.append(target.path)
            }
        }
        try? fm.removeItem(at: appliedStateURL(entry: entry))
        AutofixLog.event("removed autofix \(state.autofixID) from \(entry.title); restored \(restored.count) item(s), deleted \(deleted.count) created item(s)")
        return [
            "ok": true,
            "removed": true,
            "autofix_id": state.autofixID,
            "title": state.title,
            "game": entry.title,
            "restored": restored,
            "deleted": deleted,
            "backup_folder": backupRoot(entry: entry).path,
        ]
    }
}
