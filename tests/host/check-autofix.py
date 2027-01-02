#!/usr/bin/env python3
"""Static checks for Madeira's fork-only native Autofix.

No Xcode/Swift compiler is needed: checks the new-file manifest support, atomic
create/rollback/remove wiring and the agent/author docs that T3 reads.
"""
from pathlib import Path
import sys

root = Path(__file__).resolve().parents[2]
models = (root / 'app/Madeira/SwiftAutofix/AutofixModels.swift').read_text()
actions = (root / 'app/Madeira/SwiftAutofix/AutofixActions.swift').read_text()
bridge = (root / 'app/Madeira/SwiftAutofix/AutofixBridge.swift').read_text()
# The catalog moved to sinesterrr/madeira-autofix; docs live there now, so only
# check local copies when present.
readme_path = root / 'autofix/README.md'
agents_path = root / 'autofix/AGENTS.md'
readme = readme_path.read_text() if readme_path.exists() else ''
agents = agents_path.read_text() if agents_path.exists() else ''
settings_view = (root / 'app/Madeira/SwiftAutofix/AutofixSettingsView.swift').read_text()
luaing_view = (root / 'app/Madeira/SwiftLuaing/LuaingViews.swift').read_text()
settings_pages = (root / 'app/Madeira/SettingsPages.swift').read_text()
app_source = (root / 'app/Madeira/MadeiraApp.swift').read_text()

failures = []

def need(label, condition):
    if not condition:
        failures.append(label)

# Catalog URL is user-editable in the Autofix settings section.
need('settings has catalog URL input', 'TextField("Autofix catalog URL", text: catalogBinding)' in settings_view)
need('catalog URL persists', 'AutofixSettings.catalogURL = value' in settings_view and 'AutofixSettings.catalogURL = catalogURL' in settings_view)
need('default catalog points at madeira-autofix repo',
     'sinesterrr/madeira-autofix/main/autofix/index.json' in models)

# Manifest model + parser.
need('AutofixFileSpec has create flag', 'let create: Bool' in models)
need('manifest parser reads create bool', 'AutofixJSON.bool(dict["create"])' in models)
need('manifest rejects create without source or with edits',
     'if create && (source == nil || !edits.isEmpty)' in models)
need('AutofixJSON.bool exists', 'static func bool(_ value: Any?) -> Bool?' in models)

# Target resolution and path safety.
need('resolveAutofixTarget exists', 'private static func resolveAutofixTarget' in actions)
need('source URL resolves under autofix folder via relativeURL', 'AutofixJSON.relativeURL(base: folderURL, path: source)' in actions)
need('source containment guard', 'sourceURL.path.hasPrefix(folderPrefix)' in actions)
need('duplicate target guard', 'seenTargets.insert(targetKey).inserted' in actions)
need('Hydra nested game folder helper', 'private static func gameFolderURL' in actions and 'Hydra/<title>' in actions)
need('game path normalizes separators/traversal', 'gamePathComponents(entry.relativePath)' in actions and '$0 != ".."' in actions)
need('resolveAutofixTarget checks create', 'if create {' in actions)
need('normalizeAutofixTargetPath rejects ..', 'contains("..")' in actions)
need('validateCreateTarget exists', 'private static func validateCreateTarget' in actions)
need('create rejects symlinks', 'if isSymlink(current)' in actions)
need('create rejects existing dirs/targets',
     'Autofix create target is a directory' in actions and 'Autofix create target already exists' in actions)
need('create validates parent escape',
     'Autofix create path escapes drive_c' in actions)

# Atomic create and permissions.
need('createNewFile exists', 'private static func createNewFile' in actions)
need('create uses temp file and move', '.autofix-create-' in actions and 'fm.moveItem(at: temp, to: target)' in actions)
need('create sets 0644 permissions', '.posixPermissions: 0o644' in actions)

# Apply / rollback / remove.
need('prepared tracks isNew', 'let isNew: Bool' in actions)
need('new file skips original hash/edits', 'if item.isNew {' in actions)
need('new file recorded as created', 'AutofixAppliedEntry(kind: "created"' in actions)
need('created entry stores portable drive-relative target', 'AutofixAppliedEntry(kind: "created", target: driveRelativePath(item.target), backup: "")' in actions)
need('existing file entry stores portable target and relative backup',
     'AutofixAppliedEntry(kind: "file", target: relativeTarget, backup: relativeTarget)' in actions)
need('game_config entry stores portable key and backup name',
     'AutofixAppliedEntry(kind: "game_config", target: entry.windowsPath, backup: "game-config.cfg")' in actions)
need('global_config entry stores portable key and backup name',
     'AutofixAppliedEntry(kind: "global_config", target: "global_config", backup: "global-madeira.cfg")' in actions)
need('apply returns created_files', '"created_files":' in actions)
need('apply returns portable file names', '"files": appliedEntries.filter { $0.kind == "file" || $0.kind == "created" }.map { $0.target }' in actions)
need('rollback deletes created file', 'if applied.kind == "created"' in actions and 'try? fm.removeItem(at: target)' in actions)
need('remove deletes created files', 'var deleted: [String] = []' in actions and '"deleted": deleted' in actions)
need('portable drive target resolver exists', 'resolvePortableDriveTarget' in actions)
need('legacy /drive_c/ absolute remap exists', 'range(of: "/drive_c/")' in actions)
need('legacy /backups/ relative remap exists', 'range(of: "/backups/")' in actions)
need('target resolver uses current container for config/global',
     'case "game_config":' in actions and 'GameProfile(windowsPath: entry.windowsPath).url' in actions and 'MadeiraConfig.url' in actions)
need('backup resolver resolves against current backupRoot',
     'resolveAppliedBackup' in actions and 'AutofixJSON.relativeURL(base: root, path: safe)' in actions)
need('rollback uses resolver helper', 'rollbackAppliedEntries(appliedEntries, entry: entry)' in actions)

# Bridge/UI behavior: manual start and background keep-alive.
need('bridge keeps background alive', 'SteamDownloadBackground(source: "Autofix", suffix: "autofix")' in bridge)
need('bridge has manual start message', 'func sendBeginFixingMessage()' in bridge)
start_slice = bridge.split('func startWatching() async')[1].split('func sendBeginFixingMessage')[0]
need('bridge startWatching does not send message',
     'func startWatching() async' in bridge and 'client.sendMessage' not in start_slice)
need('bridge persists running state for restart resume',
     'AutofixSettings.enabled = true' in bridge and 'AutofixSettings.enabled = false' in bridge)
need('bridge resumes saved state on app launch', 'resumeIfEnabled()' in app_source and 'func resumeIfEnabled()' in bridge)
need('bridge has Stop Autofix action', 'func stopAutofix()' in bridge and 'Stop Autofix' in settings_view and 'Stop Autofix' in luaing_view)
need('bridge retries transient initial connection instead of turning Autofix off',
     'Reconnecting to T3' in bridge and 'connectedOnce' in bridge)
need('Autofix lives under Luaing, not Settings',
     'AutofixSettingsSheet' in settings_view and 'showAutofix' in luaing_view
     and 'AutofixSettingsSheet()' in luaing_view and 'case .autofix' not in settings_pages
     and 'AutofixSettingsSection' not in settings_pages)

# Docs for T3 / users (when the catalog is checked out locally).
for name, text in [('README', readme), ('AGENTS', agents)]:
    if not text:
        continue
    need(f'{name} documents create: true', '"create": true' in text)
    need(f'{name} documents created_files', 'created_files' in text)
    need(f'{name} documents create path safety', '0644' in text and 'symlink' in text)
    need(f'{name} documents created remove', 'kind: "created"' in text or 'kind `created`' in text)
    need(f'{name} documents reinstall/portable applied state', 'applied.json' in text and ('container' in text.lower() or 'reinstall' in text.lower()))

if failures:
    print('FAIL: ' + '; '.join(failures), file=sys.stderr)
    sys.exit(1)
print('Autofix checks passed: new-file creation, path safety, rollback/remove, restart resume, Luaing entry and docs')
