// SPDX-License-Identifier: GPL-3.0-or-later
// Fork-only native Autofix: small MCP client for T3 Connect.
//
// Uses only thread reading, thread sending and attachment upload tools. The token is a scoped
// orchestration bearer session stored in the Keychain.

import Foundation

enum AutofixT3Error: LocalizedError {
    case badEndpoint
    case unauthorized
    case http(Int, String)
    case rpc(String)
    case tool(String)
    case badResponse(String)
    case upload(String)

    var errorDescription: String? {
        switch self {
        case .badEndpoint:
            return "The T3 MCP URL is not a valid https URL."
        case .unauthorized:
            return "T3 did not accept the token. Issue a new token and paste it again."
        case .http(let code, let body):
            return body.isEmpty ? "T3 answered HTTP \(code)." : "T3 answered HTTP \(code): \(body)"
        case .rpc(let message):
            return message.isEmpty ? "T3 returned an MCP error." : message
        case .tool(let message):
            return message.isEmpty ? "T3 refused the request." : message
        case .badResponse(let what):
            return "T3 sent a reply Madeira could not read (\(what))."
        case .upload(let message):
            return "The Autofix attachment upload failed: \(message)"
        }
    }
}

struct AutofixThreadItem {
    let position: Int
    let type: String
    let createdBy: String
    let status: String
    let itemId: String?
    let text: String
    let textTruncated: Bool
    let nextTextOffset: Int?
}

struct AutofixThreadPage {
    let threadID: String
    let title: String
    let status: String
    let activeRunID: String?
    let latestRunID: String?
    let items: [AutofixThreadItem]
    let nextPosition: Int
}

actor AutofixT3Client {
    private let endpoint: String
    private let token: String
    private let session: URLSession
    private var mcpSessionID: String?
    private var initialized = false
    private var requestID = 0

    init(endpoint: String, token: String) {
        self.endpoint = endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        self.token = token.trimmingCharacters(in: .whitespacesAndNewlines)
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 300
        config.waitsForConnectivity = false
        config.httpAdditionalHeaders = ["Accept-Encoding": "gzip, deflate"]
        self.session = URLSession(configuration: config)
    }

    private struct RawResponse {
        let object: [String: Any]
        let headers: [AnyHashable: Any]
        let status: Int
    }

    private func nextID() -> Int {
        requestID += 1
        return requestID
    }

    private func rpc(_ method: String, params: [String: Any]) async throws -> RawResponse {
        guard let url = URL(string: endpoint) else { throw AutofixT3Error.badEndpoint }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("2025-06-18", forHTTPHeaderField: "MCP-Protocol-Version")
        if let mcpSessionID, !mcpSessionID.isEmpty {
            request.setValue(mcpSessionID, forHTTPHeaderField: "Mcp-Session-Id")
        }
        let body: [String: Any] = ["jsonrpc": "2.0", "id": nextID(), "method": method, "params": params]
        request.httpBody = try JSONSerialization.data(withJSONObject: body, options: [])
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw AutofixT3Error.badResponse("no HTTP response") }
        if http.statusCode == 401 || http.statusCode == 403 { throw AutofixT3Error.unauthorized }
        guard (200...299).contains(http.statusCode) else {
            let text = String(decoding: data.prefix(300), as: UTF8.self)
            throw AutofixT3Error.http(http.statusCode, text)
        }
        let parsed = try parseResponse(data, contentType: http.value(forHTTPHeaderField: "Content-Type") ?? "")
        if let sid = http.value(forHTTPHeaderField: "mcp-session-id"), !sid.isEmpty {
            mcpSessionID = sid
        }
        if let error = parsed.object["error"] as? [String: Any] {
            throw AutofixT3Error.rpc(AutofixJSON.string(error["message"]) ?? "MCP error")
        }
        return RawResponse(object: parsed.object, headers: http.allHeaderFields, status: http.statusCode)
    }

    private func parseResponse(_ data: Data, contentType: String) throws -> (object: [String: Any], data: Data) {
        if contentType.lowercased().contains("text/event-stream"),
           let text = String(data: data, encoding: .utf8) {
            var last: [String: Any]?
            for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
                let rawLine = String(line)
                guard rawLine.hasPrefix("data:") else { continue }
                let payload = rawLine.dropFirst(5).trimmingCharacters(in: .whitespaces)
                guard !payload.isEmpty, let d = payload.data(using: .utf8),
                      let parsedObject = try? JSONSerialization.jsonObject(with: d),
                      let obj = parsedObject as? [String: Any] else { continue }
                last = obj
            }
            guard let last else { throw AutofixT3Error.badResponse("empty event stream") }
            return (last, data)
        }
        guard let raw = try? JSONSerialization.jsonObject(with: data),
              let object = raw as? [String: Any] else {
            throw AutofixT3Error.badResponse("not JSON")
        }
        return (object, data)
    }

    private func ensureInitialized() async throws {
        guard !initialized else { return }
        let params: [String: Any] = [
            "protocolVersion": "2025-06-18",
            "capabilities": [String: Any](),
            "clientInfo": ["name": "MadeiraAutofix", "version": "1.0"],
        ]
        let response = try await rpc("initialize", params: params)
        _ = response
        let notification: [String: Any] = ["jsonrpc": "2.0", "method": "notifications/initialized", "params": [String: Any]()]
        if let url = URL(string: endpoint) {
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            request.setValue("2025-06-18", forHTTPHeaderField: "MCP-Protocol-Version")
            if let mcpSessionID, !mcpSessionID.isEmpty {
                request.setValue(mcpSessionID, forHTTPHeaderField: "Mcp-Session-Id")
            }
            request.httpBody = try? JSONSerialization.data(withJSONObject: notification)
            _ = try? await session.data(for: request)
        }
        initialized = true
    }

    private func callTool(_ name: String, arguments: [String: Any]) async throws -> [String: Any] {
        try await ensureInitialized()
        let response = try await rpc("tools/call", params: ["name": name, "arguments": arguments])
        let result = AutofixJSON.dictionary(response.object["result"])
        if (result["isError"] as? Bool) == true {
            let text = toolText(result)
            throw AutofixT3Error.tool(text.isEmpty ? "Tool error" : text)
        }
        if let structured = result["structuredContent"] as? [String: Any] {
            return structured
        }
        let content = result["content"] as? [Any] ?? []
        for raw in content {
            guard let part = raw as? [String: Any], AutofixJSON.string(part["type"]) == "text",
                  let text = AutofixJSON.string(part["text"]) else { continue }
            if let data = text.data(using: .utf8),
               let rawObj = try? JSONSerialization.jsonObject(with: data),
               let object = rawObj as? [String: Any] {
                return object
            }
        }
        return result
    }

    private func toolText(_ result: [String: Any]) -> String {
        let content = result["content"] as? [Any] ?? []
        return content.compactMap { item -> String? in
            guard let dict = item as? [String: Any] else { return nil }
            return AutofixJSON.string(dict["text"])
        }.joined(separator: "\n")
    }

    func readThread(threadID: String, afterPosition: Int? = nil, limit: Int = 50, maxCharsPerItem: Int = 20000) async throws -> AutofixThreadPage {
        var args: [String: Any] = [
            "threadId": threadID,
            "limit": max(1, min(100, limit)),
            "maxCharsPerItem": maxCharsPerItem,
        ]
        if let afterPosition { args["afterPosition"] = afterPosition }
        let result = try await callTool("t3_thread_read", arguments: args)
        let thread = AutofixJSON.dictionary(result["thread"])
        let threadIDReturned = AutofixJSON.string(thread["threadId"]) ?? AutofixJSON.string(result["threadId"]) ?? threadID
        let title = AutofixJSON.string(thread["title"]) ?? AutofixJSON.string(result["title"]) ?? ""
        let status = AutofixJSON.string(thread["status"]) ?? AutofixJSON.string(result["status"]) ?? ""
        let activeRun = AutofixJSON.string(thread["activeRunId"]) ?? AutofixJSON.string(result["activeRunId"])
        let latestRun = AutofixJSON.string(thread["latestRunId"]) ?? AutofixJSON.string(result["latestRunId"])
        var items: [AutofixThreadItem] = []
        for raw in result["items"] as? [Any] ?? [] {
            guard let dict = raw as? [String: Any] else { continue }
            let position = AutofixJSON.int(dict["position"]) ?? 0
            let type = AutofixJSON.string(dict["type"]) ?? ""
            let createdBy = AutofixJSON.string(dict["createdBy"]) ?? ""
            let itemStatus = AutofixJSON.string(dict["status"]) ?? ""
            let text = AutofixJSON.string(dict["text"]) ?? ""
            items.append(AutofixThreadItem(
                position: position,
                type: type,
                createdBy: createdBy,
                status: itemStatus,
                itemId: AutofixJSON.string(dict["itemId"]),
                text: text,
                textTruncated: (dict["textTruncated"] as? Bool) ?? false,
                nextTextOffset: AutofixJSON.int(dict["nextTextOffset"])
            ))
        }
        let maxItem = (items.map(\.position).max() ?? afterPosition) ?? 0
        let nextPosition = max(AutofixJSON.int(result["nextPosition"]) ?? maxItem, maxItem)
        return AutofixThreadPage(threadID: threadIDReturned, title: title, status: status, activeRunID: activeRun, latestRunID: latestRun, items: items, nextPosition: nextPosition)
    }

    func validateThread(_ threadID: String) async throws -> AutofixThreadPage {
        let page = try await readThread(threadID: threadID, limit: 1)
        guard page.threadID.lowercased() == threadID.lowercased() else {
            throw AutofixT3Error.tool("T3 returned a different thread than the one pasted.")
        }
        return page
    }

    func sendMessage(threadID: String, message: String, attachments: [AutofixOutgoingAttachment] = []) async throws {
        let trimmed = String(message.prefix(110_000))
        if attachments.isEmpty {
            _ = try await callTool("t3_thread_send", arguments: [
                "threadId": threadID,
                "message": trimmed,
                "mode": "auto",
                "clientRequestId": UUID().uuidString,
            ])
            return
        }
        var refs: [[String: Any]] = []
        for attachment in attachments.prefix(8) {
            let prepared = try await callTool("t3_attachment_prepare_upload", arguments: [
                "upload": [
                    "type": "file",
                    "name": attachment.name,
                    "mimeType": attachment.mimeType,
                    "sizeBytes": attachment.data.count,
                ],
            ])
            guard let attachmentID = AutofixJSON.string(prepared["attachmentId"]), !attachmentID.isEmpty else {
                throw AutofixT3Error.badResponse("attachment id")
            }
            guard let uploadURL = uploadURL(from: prepared) else {
                throw AutofixT3Error.upload("T3 did not return an upload URL")
            }
            try await upload(attachment.data, to: uploadURL)
            refs.append([
                "type": "file",
                "id": attachmentID,
                "name": attachment.name,
                "mimeType": attachment.mimeType,
                "sizeBytes": attachment.data.count,
            ])
        }
        _ = try await callTool("t3_thread_send_attachments", arguments: [
            "threadId": threadID,
            "message": trimmed,
            "attachments": refs,
            "clientRequestId": UUID().uuidString,
        ])
    }

    private func endpointBaseURL() -> URL? {
        guard var components = URLComponents(string: endpoint) else { return nil }
        components.path = "/"
        components.query = nil
        components.fragment = nil
        return components.url
    }

    private func uploadURL(from prepared: [String: Any]) -> URL? {
        if let relative = AutofixJSON.string(prepared["relativeUrl"]), !relative.isEmpty,
           let base = endpointBaseURL(), let url = URL(string: relative, relativeTo: base)?.absoluteURL {
            return url
        }
        if let raw = AutofixJSON.string(prepared["uploadUrl"]), let url = URL(string: raw) {
            if let host = url.host?.lowercased(), host == "127.0.0.1" || host == "localhost",
               let base = endpointBaseURL(), var components = URLComponents(url: url, resolvingAgainstBaseURL: false) {
                components.scheme = base.scheme
                components.host = base.host
                components.port = base.port
                return components.url
            }
            return url
        }
        return nil
    }

    private func upload(_ data: Data, to url: URL) async throws {
        var request = URLRequest(url: url, timeoutInterval: 240)
        request.httpMethod = "POST"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        request.httpBody = data
        do {
            let (body, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else { throw AutofixT3Error.upload("no HTTP response") }
            guard (200...299).contains(http.statusCode) else {
                let text = String(decoding: body.prefix(200), as: UTF8.self)
                throw AutofixT3Error.upload("HTTP \(http.statusCode) \(text)")
            }
        } catch let error as AutofixT3Error {
            throw error
        } catch {
            throw AutofixT3Error.upload(error.localizedDescription)
        }
    }
}
