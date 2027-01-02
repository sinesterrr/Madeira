// SPDX-License-Identifier: GPL-3.0-or-later
// Fork-only native Autofix sheet (opened from the Luaing tab).

import SwiftUI
import UIKit

struct AutofixSettingsSection: View {
    @ObservedObject private var center = AutofixCenter.shared
    @State private var endpoint = AutofixSettings.endpoint
    @State private var token = ""
    @State private var thread = AutofixSettings.threadID
    @State private var catalogURL = AutofixSettings.catalogURL
    @State private var actionMessage = ""
    @State private var actionError = ""
    @State private var busy = false

    private var games: [LibraryEntry] {
        LibraryModel.shared.entries
            .filter { $0.desktop != true }
            .sorted { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }
    }

    private var selectedEntry: LibraryEntry? {
        AutofixActions.selectedEntry()
    }

    private var catalogBinding: Binding<String> {
        Binding(
            get: { catalogURL },
            set: { value in
                catalogURL = value
                AutofixSettings.catalogURL = value
            }
        )
    }

    private var selectedGameRunning: Bool {
        guard let selectedEntry else { return false }
        return LibraryModel.shared.current != nil && LibraryModel.shared.activeEntry?.id == selectedEntry.id
    }

    var body: some View {
        Section {
            TextField("T3 MCP URL", text: $endpoint)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)
            SecureField(center.tokenSaved() ? "Token saved — paste a new token to replace" : "T3 bearer token", text: $token)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            TextField("T3 thread ID or t3-thread:// link", text: $thread)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            HStack {
                Button {
                    Task {
                        busy = true
                        let ok = await center.saveAndConnect(endpoint: endpoint, token: token, thread: thread)
                        busy = false
                        if ok {
                            token = ""
                            thread = AutofixSettings.threadID
                            actionError = ""
                        } else {
                            actionError = center.lastError ?? "Could not connect to T3."
                        }
                    }
                } label: {
                    Label(center.connected ? "Reconnect" : "Save & Connect", systemImage: "link")
                }
                .disabled(busy || center.busy)
                if center.tokenSaved() {
                    Button("Clear token", role: .destructive) {
                        center.clearToken()
                        token = ""
                    }
                }
            }
            if center.connected {
                HStack {
                    Text("Thread")
                    Spacer()
                    Text(center.threadTitle.isEmpty ? AutofixSettings.threadID : center.threadTitle)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                if !AutofixSettings.threadID.isEmpty {
                    Button {
                        UIPasteboard.general.string = AutofixSettings.threadID
                        actionMessage = "Thread ID copied."
                    } label: {
                        Label("Copy thread ID", systemImage: "doc.on.doc")
                    }
                }
            }
            HStack {
                Text("Status")
                Spacer()
                Text(center.statusText)
                    .font(.footnote)
                    .foregroundStyle(center.lastError == nil ? Color.secondary : Color.red)
                    .multilineTextAlignment(.trailing)
            }
            if let error = center.lastError, !error.isEmpty {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.red)
            }
            if center.enabled {
                Button(role: .destructive) {
                    center.stopAutofix()
                    actionError = ""
                    actionMessage = "Autofix stopped."
                } label: {
                    Label("Stop Autofix", systemImage: "stop.circle")
                }
            }
        } header: {
            Text("T3 Code")
        } footer: {
            Text("Open a thread in T3 Code, paste its link or ID here, paste a scoped T3 bearer token once, then Save & Connect. Madeira keeps watching that thread in the background while Autofix is active, remembers it when Madeira closes and reopens, and resumes automatically. Tap Stop Autofix to stop it. T3 reads Madeira/autofix/AGENTS.md for the AutoFix tool list.")
        }
        .onAppear {
            endpoint = AutofixSettings.endpoint
            thread = AutofixSettings.threadID
            catalogURL = AutofixSettings.catalogURL
            center.refreshAppliedState()
            center.resumeIfEnabled()
            Task { _ = try? await center.refreshCatalog(force: false) }
        }

        Section {
            Picker("Game", selection: Binding(
                get: { center.selectedGameID },
                set: { center.selectGame($0) }
            )) {
                Text("Select a game").tag("")
                ForEach(games) { game in
                    Text(game.title).tag(game.id.uuidString)
                }
            }
            if let entry = selectedEntry {
                HStack {
                    Text("JIT")
                    Spacer()
                    Text((AutofixActions.jitStatus()["message"] as? String) ?? "")
                        .font(.footnote)
                        .foregroundStyle((AutofixActions.jitStatus()["jit_ready"] as? Bool) == true ? .green : .orange)
                        .multilineTextAlignment(.trailing)
                }
                HStack {
                    Text("Config")
                    Spacer()
                    Text("\(GameProfile(windowsPath: entry.windowsPath).values.count) line(s)")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                HStack {
                    Text("Running")
                    Spacer()
                    Text(selectedGameRunning ? "yes" : "no")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                HStack {
                    Text("Backups")
                    Spacer()
                    Text(AutofixActions.backupRoot(entry: entry).path)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.trailing)
                        .lineLimit(2)
                }
                if center.enabled {
                    Text("Autofix is running and remembered across app restarts. Use Stop Autofix above to stop it.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    Button {
                        Task {
                            busy = true
                            await center.startWatching()
                            busy = false
                        }
                    } label: {
                        Label("Start Autofix", systemImage: "play.circle")
                    }
                    .disabled(busy || center.busy || center.selectedGameID.isEmpty)
                }

                Button {
                    Task {
                        busy = true
                        actionError = ""
                        await center.sendBeginFixingMessage()
                        busy = false
                        if let error = center.lastError, !error.isEmpty {
                            actionError = error
                        } else {
                            actionMessage = "Begin fixing message sent to T3."
                        }
                    }
                } label: {
                    Label("Send begin fixing message", systemImage: "paperplane")
                }
                .disabled(busy || center.busy || center.selectedGameID.isEmpty || !center.connected)

                Text("Send begin fixing message only once when starting a new game. Restarting or reconnecting Madeira never sends it automatically.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if !center.connected {
                    Text("Connect T3 first.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } else {
                Text("Pick a game from the library first.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        } header: {
            Text("Game")
        } footer: {
            Text("T3 can inspect the selected game, run/stop it, take screenshots, read logs, edit configs, upload game files, and test autofixes through this thread. Engine, Wine, FEX and DXMT files are never touched.")
        }

        Section {
            TextField("Autofix catalog URL", text: catalogBinding)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)
                .onSubmit {
                    AutofixSettings.catalogURL = catalogURL
                }
            Text("Default: \(AutofixSettings.defaultCatalogURL)")
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .lineLimit(2)
            Button {
                Task {
                    busy = true
                    actionError = ""
                    AutofixSettings.catalogURL = catalogURL
                    do {
                        let result = try await center.refreshCatalog(force: true)
                        actionMessage = "\(AutofixJSON.int(result["count"]) ?? 0) autofix(es) in catalog."
                    } catch {
                        actionError = error.localizedDescription
                    }
                    busy = false
                }
            } label: {
                Label("Refresh autofixes", systemImage: "arrow.triangle.2.circlepath")
            }
            .disabled(busy || center.busy)

            if let entry = selectedEntry {
                let matches = center.matchingAutofixes()
                if let applied = center.appliedAutofix {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Applied: \(applied.title)")
                            .font(.subheadline.weight(.semibold))
                        Text("Originals backed up in \(AutofixActions.backupRoot(entry: entry).path)")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    Button(role: .destructive) {
                        do {
                            let result = try center.removeAppliedAutofix()
                            actionError = ""
                            actionMessage = (result["removed"] as? Bool) == true ? "Autofix removed; originals restored." : "No autofix was applied."
                        } catch {
                            actionMessage = ""
                            actionError = error.localizedDescription
                        }
                    } label: {
                        Label("Remove autofix", systemImage: "arrow.uturn.backward")
                    }
                    .disabled(busy || center.busy || selectedGameRunning)
                }
                if matches.isEmpty {
                    Text(center.catalogStatus.isEmpty ? "No autofix for this game yet. Tap Refresh autofixes." : "No autofix for this game yet.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(matches) { item in
                        VStack(alignment: .leading, spacing: 6) {
                            Text(item.title)
                                .font(.subheadline.weight(.semibold))
                            if !item.description.isEmpty {
                                Text(item.description)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            if !item.files.isEmpty {
                                Text(item.files.joined(separator: ", "))
                                    .font(.caption.monospaced())
                                    .foregroundStyle(.secondary)
                            }
                            Button {
                                Task {
                                    busy = true
                                    actionError = ""
                                    do {
                                        let result = try await center.applyAutofix(id: item.id)
                                        let files = (result["files"] as? [String]) ?? []
                                        actionMessage = "Applied autofix: \(item.title)" + (files.isEmpty ? "" : " — \(files.joined(separator: ", "))")
                                    } catch {
                                        actionMessage = ""
                                        actionError = error.localizedDescription
                                    }
                                    busy = false
                                }
                            } label: {
                                Label("Apply autofix", systemImage: "wand.and.stars")
                            }
                            .disabled(busy || center.busy || selectedGameRunning || center.appliedAutofix != nil)
                        }
                        .padding(.vertical, 4)
                    }
                }
            } else {
                Text("Select a game to see its autofixes.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            if !actionMessage.isEmpty {
                Text(actionMessage)
                    .font(.caption)
                    .foregroundStyle(.green)
            }
            if !actionError.isEmpty {
                Text(actionError)
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        } header: {
            Text("Autofixes")
        } footer: {
            Text("Autofixes come from the catalog URL above (the autofix/index.json in your autofix repo). Applying one backs up the original game exe/dll/config into drive_c/backups/<GameName>/ first. Remove autofix restores those originals. Apply autofix is disabled while the game is running.")
        }

        if !center.activity.isEmpty {
            Section("Activity") {
                ForEach(Array(center.activity.suffix(12).indices), id: \.self) { index in
                    Text(center.activity[index])
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                }
            }
        }
    }
}

/// Autofix sheet opened from the Luaing tab. Autofix is intentionally not a
/// Settings page; all controls live under Luaing.
struct AutofixSettingsSheet: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                AutofixSettingsSection()
            }
            .navigationTitle("Autofix")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }
}
