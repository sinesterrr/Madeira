# AutoFix Agent Guide (for T3 Code)

This file tells the T3 Code agent everything Madeira's native AutoFix can do on the
device. Read this first before sending `AUTOFIX_ACTION` messages.

## Hard rules — read before touching anything

- **NEVER modify engine, Wine, FEX, DXMT, Metal, MoltenVK or other emulator/runtime code
  or files.** Not on the phone, not in the repo, not in a PR.
- **Always fix the game's own files/config** (the game's `.exe`, `.dll`, config lines or
  game data under `drive_c`) so the game becomes compatible with Madeira's existing
  engine. That compatibility fix is called an **autofix**.
- Do not edit Madeira upstream source as part of an AutoFix. The end result is an
  autofix under this `autofix/` folder applied on the phone.
- Do not delete or overwrite a user's game originals without a backup: the app backs
  them up under `drive_c/backups/<GameName>/` and **Remove autofix** restores them.
- Only touch files under `drive_c` through the tools below. Paths with `..` and
  symlinks are rejected.
- Never ask for the user's game binaries to be uploaded unless needed for diagnosis;
  `list_files`, `search_file`, `read_file` and chunked `upload_file` can inspect them.

## How the phone ↔ T3 conversation works

Madeira exposes Settings › **Autofix**:

- The user configures the MCP URL, OAuth MCP token and one fixed T3 thread.
- **Start Autofix** starts polling that thread in the background (iOS continued
  processing / notch keep-alive). It never messages T3 by itself.
- **Send begin fixing message** is a separate button the user presses once when
  starting a new game. It sends:

```
[MADEIRA_AUTOFIX_START]
{ "job_id": "...", "game": "...", "selected_game": {...}, "jit": {...},
  "available_actions": [...], "autofix_catalog_url": "...",
  "autofix_repo_folder": "Madeira/autofix/ ...",
  "agents_md": "Madeira/autofix/AGENTS.md ...", "protocol": "...",
  "instructions": "..." }
```

- Restarting/reconnecting Madeira does **not** resend `[MADEIRA_AUTOFIX_START]`; the
  app resumes polling from its saved thread position. Do not expect repeated start
  messages and do not rely on them.
- The user may also talk to you directly in the same thread to tell you to begin.

To make the phone do something, reply in the same thread with `AUTOFIX_ACTION`
followed by one JSON object:

```
AUTOFIX_ACTION
{"action":"get_game_info","arguments":{}}
```

Madeira executes it and replies in the same thread with:

```
AUTOFIX_TOOL_RESULT
{"job_id":"...","results":[{"id":"...","action":"get_game_info","ok":true,"result":{...}}],"attachments_note":"..."}
```

- Include `"id"` on actions if you want to correlate results.
- Up to **12 actions** per assistant message are executed in order.
- An action with `ok:false` has `"error"` in its result.
- Screenshots, logs and `upload_file` chunks arrive as T3 attachments on the
  `AUTOFIX_TOOL_RESULT` message.
- Only completed assistant messages are read. If the phone app is in the background,
  the keep-alive lets polling continue; if iOS pauses it, the cursor is persisted and
  polling resumes without a new start message.

## Path conventions

- `""` or `"."` = the selected game's folder under `drive_c`.
- Paths are relative to the selected game folder first, then `drive_c` root (for
  example `"voices38.dll"` or `"C:\\Game\\voices38.dll"`). `"C:\\"` is the `drive_c`
  root.
- `list_files` returns both `relative_path` (from `drive_c`) and
  `game_relative_path` (from the game folder when applicable).

## AutoFix actions

All actions are sent as `{"action":"<name>","arguments":{...}}`.

### Inspect game / JIT / config

- `get_game_info` `{}` — selected game info, running state, config text, backup folder,
  JIT status, available actions, instructions and catalog URL.
- `get_jit_status` `{}` — `get_task_allow` / `cs_debugged` / `debugger_attached` /
  `jit_ready`; `run_game` needs JIT ready.
- `get_config` `{}` — the selected game's per-game config (Application Support
  `GameConfigs/<stableHash>.cfg`).
- `set_config` — edit per-game config. Forms:
  - `{"updates":{"env.KEY":"value"}}` (replace/add keys, removing old lines)
  - `{"lines":["key = value"],"mode":"append"|"replace"}`
  - `{"text":"full config text"}`
  - `{"append":"line(s) to append"}`
  - `remove:["env.KEY"]` can be combined with `updates`.
- `get_global_config` `{}` — global `Documents/madeira.cfg` text/values.
- `set_global_config` — same forms as `set_config`; use carefully; it affects all games.

### Logs, screenshot, launch lifecycle

- `get_logs` `{"lines":250,"attach":true,"session":"optional logs/<file>.txt"}` — tail
  madeira log (scrubbed), lists recent session logs, attaches the log if ≤25 MB.
  Full session logs live in `Documents/logs/<exe>-<timestamp>.txt`.
- `screenshot` `{"scope":"game"|"app"}` — game scope requires the selected game to be
  running; returns JPEG attachment (game view or app window).
- `run_game` `{}` — launches the selected game via Madeira's normal `madeira://play` path.
  Fails if another game is running.
- `wait_game` `{"until":"started"|"window"|"ended","timeout":20}` — polls up to 120 s
  and returns outcome (`started`, `window`, `ended`, `timeout`, `launch_failed`,
  `already_stopped`, `not_running`), frame count delta, game-end line and parsed exit.
  Use `window` before `screenshot` when a game creates its window slowly.
- `stop_game` `{}` — requests quit to library.

### Files under drive_c (read / search / chunk upload)

- `list_files` `{"path":"","depth":2,"limit":500}` — browse selected game folder or
  `drive_c` root; depth 1–4, limit up to 2000.
- `file_info` `{"path":"relative/file.dll"}` — size, exists, SHA-256, PE header info
  when present (machine, image base, entry point, sections).
- `search_file` `{"path":"relative/file.exe","pattern":"75 2D ?? FF 15","start":0,"length":536870912,"max_results":20}` —
  hex byte search with `??` wildcards; scans up to 1 GiB per call, 4 MiB chunks; returns
  `offset` / `offset_hex` matches. Use this to find patch sites.
- `read_file` `{"path":"relative/file.dll","offset":0,"length":32768}` — base64 bytes,
  capped at 32 KiB per call; use for PE headers/strings/small chunks.
- `upload_file` `{"path":"relative/file.exe","offset":0,"length":33554432}` — sends raw
  file bytes as an attachment in chunks up to **32 MiB** (under T3's 50 MB limit).
  Returns `offset`, `next_offset`, `done`, `sha256`; call repeatedly with
  `offset=next_offset` until `done:true` to retrieve a large game exe/DLL for offline
  analysis or patching. Ask for only one chunk per turn if attachments get large.

### GitHub autofixes

- `refresh_autofixes` `{}` — fetch `autofix/index.json` (raw GitHub URLs are
  cache-busted with `?t=`), return count and matching entries.
- `list_autofixes` `{}` — list catalog entries matching the selected game.
- `apply_autofix` `{"id":"optional catalog id"}` — fetch and apply the matching autofix
  for the selected game. Game must be **stopped**. Validates all entries before writing;
  replaces/edits existing files (backing them up under `drive_c/backups/<GameName>/`),
  creates new files from `source` when missing or `create: true`, and writes `applied.json`.
  Returns `files`, `created_files`, config flags and backup folder.
- `remove_autofix` `{}` — restore every backed-up game file/config/global config and
  delete files created by the autofix for the selected game, then delete `applied.json`.
  Game must be **stopped**.

Action aliases exist (e.g. `logs`, `launch`, `wait`, `list_dir`, `read_game_file`,
`set_game_config`, `edit_global_config`, `install_autofix`), but prefer the canonical
names above.

## Publishing a finished autofix

While testing you may modify the phone via actions (`apply_patch`-style byte writes are
not exposed directly; use `apply_autofix` / config actions and test). When the game
works, revert the temporary phone changes with `remove_autofix` so the final state is
delivered through GitHub, then write/commit/push:

```text
autofix/
  index.json
  <game>/
    autofix.json
    files/...
```

`index.json`:

```json
{
  "format": 1,
  "autofixes": [
    {
      "id": "mgsv-voices38-and-hook",
      "title": "MGSV: voices38 + d3d11 module hook fixes",
      "game": "Metal Gear Solid V: The Phantom Pain",
      "folder": "mgsv",
      "steam_app_id": 287700,
      "exe": "mgsvtpp.exe",
      "description": "What this autofix changes and why.",
      "files": ["voices38.dll", "mgsvtpp.exe"]
    }
  ]
}
```

`<game>/autofix.json`:

```json
{
  "id": "mgsv-voices38-and-hook",
  "title": "MGSV: voices38 + d3d11 module hook fixes",
  "game": "Metal Gear Solid V: The Phantom Pain",
  "folder": "mgsv",
  "steam_app_id": 287700,
  "exe": "mgsvtpp.exe",
  "description": "What this autofix changes and why.",
  "files": [
    {
      "path": "voices38.dll",
      "source": "files/voices38-patched.dll",
      "expected_original_sha256": "optional hex",
      "expected_result_sha256": "optional hex"
    },
    {
      "path": "mgsvtpp.exe",
      "expected_original_sha256": "optional hex",
      "expected_result_sha256": "optional hex",
      "edits": [
        {"offset": 2855083, "expect": "75 2D", "replace": "EB 2D"}
      ]
    }
  ],
  "config": ["env.MADEIRA_CODESIGN_ROOTS = 1"],
  "global_config": []
}
```

Manifest rules:

- `files[].path` is relative to the game's exe folder (or `drive_c` root if needed).
- `source` is resolved with `relativeURL` under the autofix folder (`files/...`)
  and must stay inside that folder.
- The selected game folder comes from `LibraryEntry.relativePath`, including nested
  Hydra paths such as `Hydra/<title>/.../mgsvtpp.exe`; `C:/...` targets drive_c.
- `source` is relative to the autofix folder (`files/...`); use for files under GitHub's
  100 MB limit.
- Larger files (e.g. 166 MB `mgsvtpp.exe`) must use `edits` instead of `source`.
- Each edit: `offset` is a decimal byte offset in the **original** file; `expect` and
  `replace` are hex bytes of the **same length** (`""`/odd/invalid hex is rejected);
  `expect` must match before anything is written. All edits on a file use offsets in
  the original file.
- `expected_original_sha256` / `expected_result_sha256` are optional safety checks.
- `config` lines are applied to the game config; `global_config` to `madeira.cfg`.
- Commit and **push to `main`** before calling `refresh_autofixes` / `apply_autofix`;
  Madeira fetches raw GitHub and cache-busts with `?t=`.
- The app shows the files listed in `index.json` and calls the result an **autofix**.
- Originals are backed up in `drive_c/backups/<GameName>/`; tell the user they can
  use **Remove autofix** to restore them.
- `applied.json` stores portable paths (drive-relative target and backup relative to
  `drive_c/backups/<GameName>/`, plus config/global keys), so **Remove autofix** still works
  after reinstall/container change; old absolute paths from earlier builds are remapped
  using `/drive_c/` and `/backups/` suffixes.

### Adding a new game file

To add a file that is not in the game folder yet (for example Microsoft's x64
`xaudio2_7.dll`), use `source` and optionally `"create": true`:

```json
{
  "path": "xaudio2_7.dll",
  "source": "files/xaudio2_7.dll",
  "create": true,
  "expected_result_sha256": "sha256 of files/xaudio2_7.dll"
}
```

- A missing target with `source` is created (explicit `"create": true` is recommended;
  it fails clearly if the target already exists).
- Default target root is the selected game's folder; use `C:/...` to target under
  `drive_c` root. New files may not use `edits`; `expected_original_sha256` is rejected
  for new files; `expected_result_sha256` verifies the downloaded source.
- Create paths are normalized, reject `..`, existing directories and symlinks/symlink
  escapes, and are written atomically via a temp file with `0644` permissions.
- `apply_autofix` returns `created_files`; `remove_autofix` deletes created files
  (recorded as `kind: "created"`) and restores replaced/edited files from backup.

## Typical bring-up loop

1. `get_game_info`, `get_jit_status`, `get_logs`, `list_files` — understand the game and
   its folder.
2. `run_game` → `wait_game {"until":"window","timeout":60}` → `screenshot {"scope":"game"}`
   → `get_logs`; inspect failure.
3. If needed, `search_file`/`read_file`/`upload_file` to analyze game exe/DLLs.
4. Try game-side changes: config edits (`set_config`) or prepare/apply an autofix
   (`refresh_autofixes` → `apply_autofix`) after pushing it to GitHub. Never engine code.
5. Test again (`run_game`, `wait_game`, `screenshot`, `get_logs`).
6. On success, ensure the final fix exists as a pushed GitHub autofix, restore temporary
   phone changes with `remove_autofix` if needed, apply the final autofix once to verify,
   and reply with a short summary (what changed, files, how to apply/remove).
