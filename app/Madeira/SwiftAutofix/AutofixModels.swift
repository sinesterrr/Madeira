// SPDX-License-Identifier: GPL-3.0-or-later
// Fork-only native Autofix: settings, Keychain token, catalog/manifest parsing and JSON helpers.
//
// Kept under SwiftAutofix so upstream merges only touch SettingsPages and project.pbxproj.

import Foundation
import Security

enum AutofixLog {
    static func event(_ message: String) {
        LogStore.shared.log("[autofix] " + message)
    }
}

enum AutofixSettings {
    static let endpointKey = "madeira.autofix.endpoint"
    static let threadKey = "madeira.autofix.thread"
    static let gameKey = "madeira.autofix.game"
    static let enabledKey = "madeira.autofix.enabled"
    static let catalogKey = "madeira.autofix.catalog"

    static let defaultEndpoint = "https://prod-7bf0dae20dc4e970.t3coderelay.com/mcp"
    static let defaultCatalogURL = "https://raw.githubusercontent.com/sinesterrr/madeira-autofix/main/autofix/index.json"

    static var endpoint: String {
        get {
            let stored = (UserDefaults.standard.string(forKey: endpointKey) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return stored.isEmpty ? defaultEndpoint : stored
        }
        set {
            let clean = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
            UserDefaults.standard.set(clean.isEmpty ? defaultEndpoint : clean, forKey: endpointKey)
        }
    }

    static var catalogURL: String {
        get {
            let stored = (UserDefaults.standard.string(forKey: catalogKey) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return stored.isEmpty ? defaultCatalogURL : stored
        }
        set {
            let clean = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
            UserDefaults.standard.set(clean.isEmpty ? defaultCatalogURL : clean, forKey: catalogKey)
        }
    }

    static var threadID: String {
        get { normalizedThreadID(UserDefaults.standard.string(forKey: threadKey) ?? "") ?? "" }
        set {
            let clean = normalizedThreadID(newValue) ?? newValue.trimmingCharacters(in: .whitespacesAndNewlines)
            UserDefaults.standard.set(clean, forKey: threadKey)
        }
    }

    static var selectedGameID: String {
        get { UserDefaults.standard.string(forKey: gameKey) ?? "" }
        set { UserDefaults.standard.set(newValue, forKey: gameKey) }
    }

    static var enabled: Bool {
        get { UserDefaults.standard.bool(forKey: enabledKey) }
        set { UserDefaults.standard.set(newValue, forKey: enabledKey) }
    }

    private static func cursorKey(_ threadID: String) -> String {
        "madeira.autofix.position." + threadID
    }

    /// Last T3 thread position this app processed, persisted so an app restart resumes
    /// the same thread without replaying old messages or skipping new AUTOFIX_ACTIONs.
    static func cursor(for threadID: String) -> Int? {
        guard !threadID.isEmpty else { return nil }
        let key = cursorKey(threadID)
        guard UserDefaults.standard.object(forKey: key) != nil else { return nil }
        return UserDefaults.standard.integer(forKey: key)
    }

    static func setCursor(_ position: Int, for threadID: String) {
        guard !threadID.isEmpty else { return }
        UserDefaults.standard.set(position, forKey: cursorKey(threadID))
    }

    static func normalizedThreadID(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let pattern = "[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}"
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        let range = NSRange(trimmed.startIndex..<trimmed.endIndex, in: trimmed)
        let matches = regex.matches(in: trimmed, range: range)
        guard let last = matches.last, let swiftRange = Range(last.range, in: trimmed) else { return nil }
        return String(trimmed[swiftRange]).lowercased()
    }
}

enum AutofixKeyStore {
    private static let service = "madeira.autofix.t3"
    private static let account = "token"

    static func load() -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess, let data = item as? Data,
              let token = String(data: data, encoding: .utf8), !token.isEmpty else { return nil }
        return token
    }

    @discardableResult
    static func save(_ token: String) -> Bool {
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        delete()
        guard !trimmed.isEmpty else { return false }
        let item: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecValueData as String: Data(trimmed.utf8),
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
            kSecAttrSynchronizable as String: false,
        ]
        return SecItemAdd(item as CFDictionary, nil) == errSecSuccess
    }

    static func delete() {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
    }
}

struct AutofixOutgoingAttachment {
    let name: String
    let mimeType: String
    let data: Data
}

struct AutofixActionResult {
    var object: [String: Any]
    var attachments: [AutofixOutgoingAttachment] = []
}

struct AutofixDirective {
    let kind: String
    let payload: [String: Any]
}

enum AutofixJSON {
    static func compactString(_ object: [String: Any]) -> String {
        guard JSONSerialization.isValidJSONObject(object),
              let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]),
              let text = String(data: data, encoding: .utf8) else { return "{}" }
        return text
    }

    static func prettyString(_ object: [String: Any]) -> String {
        guard JSONSerialization.isValidJSONObject(object),
              let data = try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys]),
              let text = String(data: data, encoding: .utf8) else { return "{}" }
        return text
    }

    static func int(_ value: Any?) -> Int? {
        if let n = value as? NSNumber { return n.intValue }
        if let s = value as? String {
            let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.lowercased().hasPrefix("0x") { return Int(trimmed.dropFirst(2), radix: 16) }
            return Int(trimmed)
        }
        return nil
    }

    static func bool(_ value: Any?) -> Bool? {
        if let b = value as? Bool { return b }
        if let n = value as? NSNumber { return n.boolValue }
        if let s = value as? String {
            switch s.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            case "1", "true", "yes": return true
            case "0", "false", "no": return false
            default: return nil
            }
        }
        return nil
    }

    static func string(_ value: Any?) -> String? {
        if let s = value as? String { return s }
        if let n = value as? NSNumber { return n.stringValue }
        return nil
    }

    static func array(_ value: Any?) -> [Any] {
        value as? [Any] ?? []
    }

    static func dictionary(_ value: Any?) -> [String: Any] {
        value as? [String: Any] ?? [:]
    }

    static func directives(in text: String) -> [AutofixDirective] {
        var out: [AutofixDirective] = []
        var cursor = text.startIndex
        while cursor < text.endIndex {
            let rest = text[cursor...]
            let actionRange = rest.range(of: "AUTOFIX_ACTION")
            let resultRange = rest.range(of: "AUTOFIX_RESULT")
            let next: (range: Range<String.Index>, kind: String)
            switch (actionRange, resultRange) {
            case (nil, nil):
                return out
            case (let a?, nil):
                next = (range: a, kind: "action")
            case (nil, let r?):
                next = (range: r, kind: "result")
            case (let a?, let r?):
                next = a.lowerBound <= r.lowerBound ? (range: a, kind: "action") : (range: r, kind: "result")
            }
            var search = next.range.upperBound
            var skipped = 0
            while search < text.endIndex && text[search] != "{" && skipped < 200 {
                search = text.index(after: search)
                skipped += 1
            }
            guard search < text.endIndex, text[search] == "{" else {
                cursor = next.range.upperBound
                continue
            }
            guard let jsonText = balancedObject(in: text, from: search),
                  let data = jsonText.data(using: .utf8),
                  let parsedObject = try? JSONSerialization.jsonObject(with: data),
                  let object = parsedObject as? [String: Any] else {
                cursor = next.range.upperBound
                continue
            }
            out.append(AutofixDirective(kind: next.kind, payload: object))
            if let endRange = text.range(of: jsonText, range: search..<text.endIndex) {
                cursor = endRange.upperBound
            } else {
                cursor = next.range.upperBound
            }
        }
        return out
    }

    private static func balancedObject(in text: String, from start: String.Index) -> String? {
        var depth = 0
        var inString = false
        var escaped = false
        var index = start
        while index < text.endIndex {
            let c = text[index]
            if inString {
                if escaped { escaped = false }
                else if c == "\\" { escaped = true }
                else if c == "\"" { inString = false }
            } else {
                if c == "\"" { inString = true }
                else if c == "{" { depth += 1 }
                else if c == "}" {
                    depth -= 1
                    if depth == 0 { return String(text[start...index]) }
                }
            }
            index = text.index(after: index)
        }
        return nil
    }

    static func safeRelativePath(_ raw: String) -> String? {
        let clean = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\\", with: "/")
        guard !clean.isEmpty, !clean.hasPrefix("/"), !clean.contains("\0") else { return nil }
        let parts = clean.split(separator: "/")
        guard !parts.contains(where: { $0 == ".." || $0 == "." }) else { return nil }
        return clean
    }

    static func relativeURL(base: URL, path: String) -> URL? {
        guard let safe = safeRelativePath(path) else { return nil }
        return safe.split(separator: "/").reduce(base) { $0.appendingPathComponent(String($1)) }
    }
}

// MARK: - Autofix catalog and manifest

struct AutofixCatalogEntry: Identifiable, Equatable {
    let id: String
    let title: String
    let game: String
    let folder: String
    let steamAppID: Int?
    let exe: String?
    let description: String
    let files: [String]
}

struct AutofixEditSpec {
    let offset: Int
    let expect: String
    let replace: String
}

struct AutofixFileSpec {
    let path: String
    let source: String?
    let expectedOriginalSHA256: String?
    let expectedResultSHA256: String?
    let edits: [AutofixEditSpec]
    /// New-file autofix entry: the target must not exist yet (an explicit `create: true`).
    /// A missing target with `source` is also treated as a create (implicit).
    let create: Bool
}

struct AutofixManifest {
    let id: String
    let title: String
    let game: String
    let folder: String
    let steamAppID: Int?
    let exe: String?
    let description: String
    let files: [AutofixFileSpec]
    let configLines: [String]
    let globalConfigLines: [String]

    static func parseCatalog(_ data: Data) -> [AutofixCatalogEntry]? {
        guard let rawObject = try? JSONSerialization.jsonObject(with: data),
              let object = rawObject as? [String: Any] else { return nil }
        let raw = object["autofixes"] as? [Any] ?? []
        var out: [AutofixCatalogEntry] = []
        for item in raw {
            guard let dict = item as? [String: Any] else { continue }
            let id = AutofixJSON.string(dict["id"])?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let folderRaw = AutofixJSON.string(dict["folder"]) ?? id
            guard !id.isEmpty, let folder = AutofixJSON.safeRelativePath(folderRaw), !folder.isEmpty else { continue }
            let title = AutofixJSON.string(dict["title"]) ?? id
            let game = AutofixJSON.string(dict["game"]) ?? title
            let steam = AutofixJSON.int(dict["steam_app_id"]) ?? AutofixJSON.int(dict["steamAppID"])
            let exe = AutofixJSON.string(dict["exe"])
            let description = AutofixJSON.string(dict["description"]) ?? ""
            let files = (dict["files"] as? [Any] ?? []).compactMap { AutofixJSON.string($0) }
            out.append(AutofixCatalogEntry(id: id, title: title, game: game, folder: folder, steamAppID: steam, exe: exe, description: description, files: files))
        }
        return out
    }

    static func parseManifest(_ data: Data, folderFallback: String) -> AutofixManifest? {
        guard let rawObject = try? JSONSerialization.jsonObject(with: data),
              let object = rawObject as? [String: Any] else { return nil }
        let id = AutofixJSON.string(object["id"]) ?? folderFallback
        let title = AutofixJSON.string(object["title"]) ?? id
        let game = AutofixJSON.string(object["game"]) ?? title
        let folder = AutofixJSON.string(object["folder"]) ?? folderFallback
        guard let safeFolder = AutofixJSON.safeRelativePath(folder), !safeFolder.isEmpty else { return nil }
        let steam = AutofixJSON.int(object["steam_app_id"]) ?? AutofixJSON.int(object["steamAppID"])
        let exe = AutofixJSON.string(object["exe"])
        let description = AutofixJSON.string(object["description"]) ?? ""
        var files: [AutofixFileSpec] = []
        for raw in object["files"] as? [Any] ?? [] {
            guard let dict = raw as? [String: Any] else { continue }
            guard let pathRaw = AutofixJSON.string(dict["path"]), let path = AutofixJSON.safeRelativePath(pathRaw) else { return nil }
            var source: String?
            if let rawSource = AutofixJSON.string(dict["source"]), !rawSource.isEmpty {
                guard let safeSource = AutofixJSON.safeRelativePath(rawSource) else { return nil }
                source = safeSource
            }
            let expectedOriginal = AutofixJSON.string(dict["expected_original_sha256"]) ?? AutofixJSON.string(dict["original_sha256"])
            let expectedResult = AutofixJSON.string(dict["expected_result_sha256"]) ?? AutofixJSON.string(dict["result_sha256"])
            let create = AutofixJSON.bool(dict["create"]) ?? false
            var edits: [AutofixEditSpec] = []
            for rawEdit in dict["edits"] as? [Any] ?? [] {
                guard let edit = rawEdit as? [String: Any],
                      let offset = AutofixJSON.int(edit["offset"]),
                      let expect = AutofixJSON.string(edit["expect"]),
                      let replace = AutofixJSON.string(edit["replace"]) else { return nil }
                edits.append(AutofixEditSpec(offset: offset, expect: expect, replace: replace))
            }
            guard source != nil || !edits.isEmpty else { return nil }
            // New files are created only from a replacement source; hex edits need an existing file.
            if create && (source == nil || !edits.isEmpty) { return nil }
            files.append(AutofixFileSpec(path: path, source: source, expectedOriginalSHA256: expectedOriginal?.lowercased(), expectedResultSHA256: expectedResult?.lowercased(), edits: edits, create: create))
        }
        let configLines = (object["config"] as? [Any] ?? []).compactMap { AutofixJSON.string($0) }
        let globalLines = (object["global_config"] as? [Any] ?? []).compactMap { AutofixJSON.string($0) }
        guard !files.isEmpty || !configLines.isEmpty || !globalLines.isEmpty else { return nil }
        return AutofixManifest(id: id, title: title, game: game, folder: safeFolder, steamAppID: steam, exe: exe, description: description, files: files, configLines: configLines, globalConfigLines: globalLines)
    }
}

struct AutofixAppliedEntry: Codable {
    let kind: String
    let target: String
    let backup: String
}

struct AutofixAppliedState: Codable {
    let autofixID: String
    let title: String
    let gameID: String
    let gameTitle: String
    let appliedAt: Double
    let entries: [AutofixAppliedEntry]
}
