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
readme = (root / 'autofix/README.md').read_text()
agents = (root / 'autofix/AGENTS.md').read_text()

failures = []

def need(label, condition):
    if not condition:
        failures.append(label)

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
need('apply returns created_files', '"created_files":' in actions)
need('rollback deletes created file', 'if applied.kind == "created"' in actions and 'try? fm.removeItem(at: target)' in actions)
need('remove deletes created files', 'var deleted: [String] = []' in actions and '"deleted": deleted' in actions)

# Bridge/UI behavior: manual start and background keep-alive.
need('bridge keeps background alive', 'SteamDownloadBackground(source: "Autofix", suffix: "autofix")' in bridge)
need('bridge has manual start message', 'func sendBeginFixingMessage()' in bridge)
start_slice = bridge.split('func startWatching() async')[1].split('func sendBeginFixingMessage')[0]
need('bridge startWatching does not send message',
     'func startWatching() async' in bridge and 'client.sendMessage' not in start_slice)

# Docs for T3 / users.
for name, text in [('README', readme), ('AGENTS', agents)]:
    need(f'{name} documents create: true', '"create": true' in text)
    need(f'{name} documents created_files', 'created_files' in text)
    need(f'{name} documents create path safety', '0644' in text and 'symlink' in text)
    need(f'{name} documents created remove', 'kind: "created"' in text or 'kind `created`' in text)

if failures:
    print('FAIL: ' + '; '.join(failures), file=sys.stderr)
    sys.exit(1)
print('Autofix checks passed: new-file creation, path safety, rollback/remove, manual start and docs')
