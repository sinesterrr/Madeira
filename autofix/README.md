# Madeira Autofixes

Autofixes are game fixes the Madeira app can list and apply. They live here in
GitHub, in `autofix/<game>/`, and are downloaded by the app from `index.json`.

The app calls them **Autofix**, **Apply autofix**, **Remove autofix**, **Restore
originals**.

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
- A file entry needs either `source` (a replacement file under `files/`) or
  `edits` (byte edits with `offset` as hex or decimal, `expect` and `replace` as
  hex bytes). Both can be used in the same manifest.
- `expected_original_sha256` checks the game file before changing it.
- `expected_result_sha256` checks the file after the autofix is applied.
- `config` lines are appended to the game's own config if not already present.
- `global_config` lines are added to `Documents/madeira.cfg` if not already
  present.
- GitHub file size limit is 100 MB per file, so large exe files should use
  `edits` instead of `source` when possible.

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

T3 can write/update an autofix here, commit and push it to GitHub `main`, then
send `AUTOFIX_ACTION` messages to Madeira (the app cache-busts raw GitHub URLs):

- `refresh_autofixes`
- `list_autofixes`
- `apply_autofix` with `{"id":"..."}`
- `remove_autofix`

Originals are restored on `remove_autofix`; once the game works, leave the
finished autofix in this folder for users to apply from Settings › Autofix.
