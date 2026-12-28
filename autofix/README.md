# Madeira Autofixes

Autofixes are game fixes the Madeira app can list and apply. They live here in
GitHub, in `autofix/<game>/`, and are downloaded by the app from `index.json`.

The app calls them **Autofix**, **Apply autofix**, **Remove autofix**, **Restore
originals**.

Agents: read [`AGENTS.md`](AGENTS.md) for the full AutoFix action/tool list, thread
protocol, manifest rules and hard rules (never change engine/Wine/FEX/DXMT code;
always fix the game's own files/config).

## Layout

```text
autofix/
  index.json
  <game>/
    autofix.json
    files/<replacement files>
```

`index.json`:

```json
{
  "format": 1,
  "autofixes": [
    {
      "id": "mgsv-en-1.0.15.4",
      "title": "Metal Gear Solid V: The Phantom Pain",
      "game": "Metal Gear Solid V",
      "folder": "mgsv",
      "steam_app_id": 287700,
      "exe": "mgsvtpp.exe",
      "files": ["voices38.dll", "mgsvtpp.exe"],
      "description": "Fixes the voices38 loader and game hook check for EN 1.0.15.4."
    }
  ]
}
```

`autofix/<game>/autofix.json`:

```json
{
  "format": 1,
  "id": "mgsv-en-1.0.15.4",
  "title": "Metal Gear Solid V: The Phantom Pain",
  "game": "Metal Gear Solid V",
  "folder": "mgsv",
  "steam_app_id": 287700,
  "exe": "mgsvtpp.exe",
  "description": "Fixes the voices38 loader and game hook check for EN 1.0.15.4.",
  "files": [
    {
      "path": "voices38.dll",
      "source": "files/voices38.dll",
      "expected_original_sha256": "...",
      "expected_result_sha256": "..."
    },
    {
      "path": "mgsvtpp.exe",
      "edits": [
        {
          "offset": "0x2B90AB",
          "expect": "75 2D",
          "replace": "EB 2D"
        }
      ],
      "expected_original_sha256": "...",
      "expected_result_sha256": "..."
    }
  ],
  "config": [
    "env.MADEIRA_EXAMPLE = 1"
  ],
  "global_config": []
}
```

Rules:

- `path` and `source` are relative and may not contain `..`.
- `source` is resolved with `relativeURL` under the autofix folder (`<folder>/...`)
  and must stay inside that folder.
- Target paths are relative to the selected game's folder (including nested Hydra
  paths like `Hydra/<title>/.../mgsvtpp.exe`); use `C:/...` for a `drive_c` path.
- A file entry needs either `source` (a replacement file under `files/`) or
  `edits` (byte edits with `offset` as hex or decimal, `expect` and `replace` as
  hex bytes). Both can be used in the same manifest for existing files.
- `expected_original_sha256` checks the game file before changing it.
- `expected_result_sha256` checks the file after the autofix is applied (and the
  downloaded source for a new file).
- `config` lines are appended to the game's own config if not already present.
- `global_config` lines are added to `Documents/madeira.cfg` if not already
  present.
- GitHub file size limit is 100 MB per file, so large exe files should use
  `edits` instead of `source` when possible.

### Adding a new file (e.g. `xaudio2_7.dll`)

A file entry with `source` can also **create a new file** when the target does not
exist yet. Add `"create": true` to require that the target is absent (it fails clearly
if a file/directory/symlink already exists at the target):

```json
{
  "path": "xaudio2_7.dll",
  "source": "files/xaudio2_7.dll",
  "create": true,
  "expected_result_sha256": "..."
}
```

New-file rules:

- A missing target with `source` is created automatically; explicit `"create": true`
  is recommended and makes an existing target an error.
- New files are created in the selected game's folder by default; use a `C:/...`
  path for a `drive_c`-relative target.
- New files cannot use `edits`; use `source` only. `expected_original_sha256` is not
  allowed for a new file; `expected_result_sha256` verifies the downloaded source.
- Path safety: normalized relative path, no `..`, no symlink escape, rejects existing
  directories/symlinks; written via temp file + atomic move with `0644` permissions.
- `remove_autofix` deletes created files (there is no original to restore) while
  existing replaced/edited files still restore from the backup folder.
- `apply_autofix` returns `created_files` alongside `files`; created entries are
  recorded in `applied.json` with `kind: "created"`.

## Applying / removing

When applied, Madeira:

1. Stops if the selected game is running.
2. Verifies matching game, original hashes, and byte edit expectations.
3. Copies original game files/config into:
   `Documents/wine/drive_c/backups/<Game Name>/`
4. Applies the autofix and verifies result hashes.
5. Stores applied state in the same backup folder.

**Remove autofix** restores every original file/config from that backup folder.
The backup folder is kept.

## T3 test loop

In Madeira Settings › Autofix, **Start Autofix** only connects and watches the T3
thread (kept alive in the background with the notch continued-processing task).
**Send begin fixing message** is a separate manual button, pressed once per new
game; restarting or reconnecting Madeira never resends it.

T3 can write/update an autofix here, commit and push it to GitHub `main`, then
send `AUTOFIX_ACTION` messages to Madeira (the app cache-busts raw GitHub URLs):

- `refresh_autofixes`
- `list_autofixes`
- `apply_autofix` with `{"id":"..."}`
- `remove_autofix`

Originals are restored on `remove_autofix`; once the game works, leave the
finished autofix in this folder for users to apply from Settings › Autofix.

- `applied.json` stores portable paths so **Remove autofix** still works after reinstall/container change; legacy absolute paths are remapped.
