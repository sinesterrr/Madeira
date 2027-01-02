# Madeira — Personal Fork Notes (sinesterrr/Madeira)

This repository is a personal fork of `willfaust/Madeira` (GPL-3.0-or-later with the
Madeira Converter Exception).  `origin` is `https://github.com/sinesterrr/Madeira`,
`upstream` is `https://github.com/willfaust/Madeira`.  Madeira runs x86-64 Windows games
on iOS 26+ using FEX-Emu, Wine (ARM64EC), DXMT and madeira-d3d12; JIT is supplied through
StikDebug/StikJIT on device.  The working checkout is intentionally only the app/fork
overlay on Linux: full IPA builds require macOS + Xcode 27 and are done by GitHub Actions.

## Fork feature: Force iPhone rumble

The GameSir X5 Lite has no vibration motors, but iOS advertises CoreHaptics on it, so
gamepad rumble is routed to the pad and the phone never feels it.  The fork adds an
opt-in global switch `env.MADEIRA_FORCE_PHONE_RUMBLE=1` (default off).  When enabled,
player 1 (slot 0) rumble is sent to an iPhone `CHHapticEngine` / Taptic Engine instead of
`GCController.haptics.supportedLocalities` / controller haptic engines.  Slot 1 and other
pads keep normal controller haptics.  It is a global setting, not a per-game Game Fix.

### Implementation map

- `app/Madeira/PadOutput.h`:
  - declares `madeira_pad_output_set_force_phone_rumble(int enabled)`.
- `app/Madeira/PadOutput.m`:
  - `g_force_phone_rumble` stores the switch (plus log line from the setter).
  - `MadeiraRumble` has a `BOOL _phone` flag.
  - `lookUpChannels` keeps the existing controller channels logic for normal mode.  In
    phone mode, only slot 0 forces `_channels = 1` and `_phone = YES`; it intentionally
    does not inspect `GCController.haptics`, so no controller haptic engine is created.
  - `playerFor:` creates `[[CHHapticEngine alloc] initAndReturnError:&err]` when `_phone`
    is YES; otherwise keeps the existing `createEngineWithLocality:` / default-locality
    logic.  Phone mode uses `CHHapticEngineLocalityDefault` for `where` logging.
  - `madeira_pad_output_configure` tears down and discards cached `g_rumble` objects and
    recreates them after reading `g_force_phone_rumble`; this prevents a cached
    `_channels`/`_phone` from a previous session or a toggled setting from leaking across
    sessions.  Keep the existing `RUMBLE_GIVE_UP` backoff, `MADEIRA_HAPTIC_GUARD` and
    `MADEIRA_HUNT_PAD_OUTPUT` behavior intact.
- `app/Madeira/GamepadInput.swift`:
  - `configuredForcePhoneRumble` reads `env.MADEIRA_FORCE_PHONE_RUMBLE` with the madeira.cfg
    precedence: `MadeiraConfig.gameValue(...)` (running game override) then
    `MadeiraConfig.get(...)` (madeira.cfg) then process environment, defaulting to off.
    Truthy values follow `MADEIRA_PAD_OUTPUT` style (`1`, `true`, `yes`, `on`).
  - `beginPadOutput` calls `madeira_pad_output_set_force_phone_rumble(...)` before
    `madeira_pad_output_configure(...)`.  Upstream currently has six `beginPadOutput`
    exits (including the non-PlayStation HID mode added in PR #727); the host test
    expects seven occurrences of `beginPadOutput(` (definition + six exits).
- `app/Madeira/SettingsPages.swift`:
  - Display and Graphics page has a **Force iPhone rumble** toggle whose binding reads and
    writes `env.MADEIRA_FORCE_PHONE_RUMBLE` in `madeira.cfg` via `MadeiraConfig.set`, with
    an English footer explaining player 1 rumble goes to the iPhone Taptic Engine.  This
    page is always visible; Controllers page is hidden unless
    `env.MADEIRA_CONTROLLERS_TAB=1`.
- `app/Madeira/ConfigCatalog.generated.swift` and `build/tools/gen-config-catalog.py`:
  - the fork adds a `Controllers` catalog entry for `env.MADEIRA_FORCE_PHONE_RUMBLE` and
    adds it to the generator `OVERLAY`.  Upstream's committed generated catalog is already
    stale relative to populated submodules in this checkout; do not treat unrelated
    `check-config-catalog.py` diffs as caused by this fork.  If regenerating, preserve the
    fork overlay and Settings row.
- `app/Madeira/Localizable.xcstrings`: `Force iPhone rumble` and its footer have all six
  translations (`de`, `es`, `ko`, `pt-BR`, `ru`, `zh-Hans`) plus English source.
- `docs/CONTROLLERS.md`: documents `env.MADEIRA_FORCE_PHONE_RUMBLE` in the pad-output table.
- `tests/host/check-pad-output.py`:
  - updated to expect seven `beginPadOutput(` occurrences, the force-phone setter,
    `initAndReturnError:`, and `g_force_phone_rumble` in `PadOutput.m`.  Run it after
    touching the pad output or settings wiring.

## Fork feature: Hydra tab

A separate, self-contained Hydra store tab lives in `app/Madeira/SwiftHydra/`.  It is kept
out of upstream's Stores, Settings, Downloads and config-catalog files so upstream syncs
only conflict on the tab hook and the Xcode project.

- `app/Madeira/SwiftHydra/HydraModels.swift`: settings (`UserDefaults` key
  `madeira.hydra.downloadWorkers`, default 8, range 1-32), TorBox Keychain item
  (`madeira.hydra.torbox`), store paths (`Application Support/Madeira/hydra/` with
  `downloads` excluded from backup; games under `drive_c/Hydra`; staging under
  `drive_c/.hydra-import`), source/feed/import/download models, title normalisation and
  archive/split-part name helpers.
- `app/Madeira/SwiftHydra/HydraService.swift`: Hydra catalogue metadata (public
  `api.hydralauncher.gg` `/catalogue/search`, `/games/{shop}/{id}/assets` and
  `/shop-details`) and the TorBox API client (`/user/me`, cache-first magnet check via
  `/torrents/createtorrent` with `add_only_if_cached=true`, `/torrents/mylist`,
  `/torrents/requestdl`, plus Web Downloads hoster creation/list/poll/link calls).
  Web Downloads first calls `/webdl/checkcached?hash=<md5(link)>&format=object`; cached
  links load the existing TorBox item, uncached ones fetch the hoster.  An uncached magnet
  is never added to the TorBox account; hoster web downloads are added explicitly when
  the user selects a hoster link and TorBox is connected.  Hydra source feed refresh
  timeout is 120 s because SteamGG/Anker feeds can be large and slow.
- `app/Madeira/SwiftHydra/HydraArchive.swift`: archive extraction. Zip/7z without a
  password use `ItchArchive` first; libarchive (loaded at run time like `ModRar`) handles
  rar/7z/tar/passwords/split volumes; path traversal, symlinks and duplicate names are
  rejected.  `filePassword` from the feed is passed through.
- `app/Madeira/SwiftHydra/HydraTransport.swift`: streaming HTTP Range downloader. Direct
  (non-torrent) links use the configured worker count (parallel Range segments when
  supported and at least 2 MB, otherwise one stream); a HEAD probe plus a 1-byte Range
  probe detects worker support, and transient network errors retry / wait for connectivity.
  `resume: true` continues partial single-stream files from their existing size and
  parallel Range files from a `.hydra-resume` segment-state sidecar saved next to the
  temporary file.  TorBox files use one stream per file.  Writes go straight to disk; no
  whole archive is held in memory.
- `app/Madeira/SwiftHydra/HydraDownloader.swift`: one-job-at-a-time queue with Pause /
  Resume / Cancel and `SteamDownloadBackground(source: "Hydra", suffix: "hydra")` +
  `BackgroundRun` integration.  Active downloads keep running when Madeira leaves the
  screen (up to `background-download` minutes, iOS 26 continued-processing progress) and
  pause cleanly when background time ends, resuming automatically when Madeira is active
  again.  Paused direct files keep partial bytes/segment state; TorBox cloud fetches
  resume by cache check/polling.  Resolves the selected link as: TorBox cached torrent
  first (when a token is connected and the selected link is a magnet), else the selected
  direct URL(s).  File-hosting page URLs are resolved before downloading:
  TorBox-supported hosters (`datanodes.to`, `vikingfile`, `gofile.io`, `1fichier.com`,
  `bzzhr.to`/Buzzheavier, `pixeldrain`) go through TorBox Web Downloads; FileKeeper is
  resolved by its page POST flow and MegaDB by its countdown/`finalDownloadUrl` redirect
  flow; unsupported hosts (FileDitch) get an error.  Direct downloads use the configured
  worker count and then extract/move loose files into staging, remove the temp
  archive/folder, flatten one top-level folder, and keep the extracted folder in
  `drive_c/Hydra/<unique title>`.  There is no `.exe` requirement and no pending
  import/program-picker step; the user adds the game manually in Madeira.  HTML error pages
  are rejected instead of being kept as a game folder.  Cancel/failure/startup sweep
  delete temp and staging folders; nothing is left behind after a successful extraction.
  `HydraDownloadCenter.enqueueDirectLink(_:)` accepts any pasted http(s) or magnet link
  using the same TorBox/hoster/direct pipeline.  Manual direct-link jobs have
  `HydraDownloadJob.isDirectLink`; `HydraDownloadStaging.prepare` returns whether it
  extracted an archive (`stagedFromArchive`).  Archives are unpacked into
  `drive_c/Hydra/<title>/` and the archive temp file is deleted; non-archive direct
  downloads are moved as plain files into `drive_c/Hydra/` (unique filename keeps the
  extension) without wrapping them in a game folder.
- `app/Madeira/SwiftHydra/HydraStore.swift`: source list/JSON feed cache (ETag, 64 MB max),
  small metadata cache (max 1500 entries), TorBox connection state; legacy `imports.json`/
  import records remain in the model but the downloader no longer creates pending imports.
- `app/Madeira/SwiftHydra/HydraViews.swift`: the Hydra tab (link-button sheet
  `HydraDirectLinkView` for pasting any download URL/magnet, download button next to the
  gear with a job-count badge, search, adaptive cards), the game detail sheet listing
  every feed URI as a selectable link row with kind badge (Torrent / Hoster · name /
  Direct file), route badge (TorBox tried/TorBox needed vs Direct vs Not supported) and
  source-feed tag (unsupported links visible but disabled), and the toolbar downloads
  sheet (`HydraDownloadsView`) grouping Active / Paused / Waiting / Failed jobs with
  progress, Pause, Resume, Cancel and Remove.  The in-tab settings sheet keeps TorBox
  token, download workers and Hydra source links.  Downloads unzip into `drive_c/Hydra`
  for manual adding in Madeira.
- Shared hooks only: `app/Madeira/NewLook.swift` (`NewLookTab.hydra`, title `Hydra`,
  symbol `shippingbox`, step ring) and `app/Madeira/Library.swift` (`hydraPath`, explicit
  iOS 18 `Tab`, `.hydra` stack branch and path case); `app/Madeira.xcodeproj/project.pbxproj`
  registers the seven files in the Madeira target Sources phase.  No changes to
  `SettingsPages.swift`, `NewLookStore`, `ConfigCatalog.generated.swift`,
  `Localizable.xcstrings`, or other upstream store files.  New UI strings are English
  literals for now; `check-translations.py` lists them as untranslated notes (the fork's
  catalog check was already failing upstream baseline).

## Fork feature: Luaing tab

A separate, self-contained LuaTools/Luaing tab lives in `app/Madeira/SwiftLuaing/`,
kept out of upstream engine/Wine/FEX/DXMT code and config-catalog files so upstream
syncs only conflict on the tab hook, a small Steam-library hook and `project.pbxproj`.

Flow: sign in to LuaTools with the Discord `/login` code, search Steam, tap a game,
then **Add to Library**. Adding does the depot preparation (fetch the LuaTools `.lua`,
fetch/validate the Windows depot keys and manifests, save them, write
`config/stplug-in/<appid>.lua` + `depotcache/*.manifest` into Wine Steam) and registers
the app in Madeira's Steam library list as **not installed**. Tapping **Download** on
its card under **Stores → Steam** uses Madeira's normal Steam download sheet/progress,
but supplies the saved LuaTools depot keys and manifests to `DepotDownloader`; it does
not download the game from the Luaing tab itself.

- `LuaingModels.swift`: LuaTools session model, Keychain storage (`madeira.luaing.auth`),
  Steam search result and job models, `.lua` parser for `addappid` / `setManifestid`
  lines, and `LuaingAddedGame` (app ID, name, install dir, depot keys/manifest IDs,
  raw `.lua`) persisted for the normal Steam download path.
- `LuaingStore.swift`: `@MainActor` `LuaingStore` with auth/search state, recent add
  jobs and `addedIDs`; `addToLibrary(game:)` fetches the LuaTools pack/manifests, saves
  them through `LuaingLibrary` under `Application Support/Madeira/luaing/
  (added.json + manifests/<appid>/<depot>_<manifest>.manifest)`, writes the Steam
  prefix files, and notifies `SteamOwnedLibrary.luaingDidChange()`. No game depot is
  downloaded here. `removeFromLibrary(appID:)` removes the saved record.
- `LuaingClient.swift`: LuaTools Discord bot-code auth (`/api/auth/code/redeem` →
  Supabase magiclink verify/refresh), public Steam store search, manifest download
  (`/api/manifest/download`, raw `.lua` or ZIP), per-depot manifest download
  (`/api/givemethemanifestpunk/<depot>/<manifest>`), and Steam prefix writes. The
  earlier optional BetterSteamTools download/install helpers remain in this file but
  are not used by the Add to Library flow.
- Fixes: a wrench toolbar button opens `LuaingFixesView`, backed by
  `LuaingFixesStore`. It fetches `/api/denuvo/listings` and `/api/denuvo/fixes`
  (LuaTools' Fixes API, covering tags such as Online Fix and Denuvo Crack) with
  search, tag filter and **My games** (Luaing-added or installed Steam games).
  Each fix offers manual **Install Manifest** (`slot=manifest`: downloads signed
  URL, writes pinned `.lua`/manifests to Wine Steam and updates the Luaing record;
  auto-update skips `source == "Fix manifest"` so pinned builds stay locked) and
  **Apply Fix** (`slot=fix`: zip extracted only into an installed, stopped game
  folder with backups/record under `.luatools-fix/`). **Revert** verifies file
  hashes before restoring backups/deleting added files. Nothing is auto-applied.
- `LuaingViews.swift`: top-level **Luaing** tab search UI, Discord code sign-in card,
  added badges, recent add rows, and a game sheet with one **Add to Library** button
  (plus **Remove from Luaing library** when added). It tells the user to open
  **Stores → Steam** and tap Download.
  A **Check for updates** button and pull-to-refresh call
  `LuaingStore.refreshAddedGames(force:)`; it re-fetches LuaTools `.lua`/manifests,
  replaces changed saved records and Steam-prefix files, and reports changed games.
- DLC: the `.lua` parser no longer skips `-- DLC` sections; keyed DLC depots and
  manifests are kept with the base game's depots (e.g. Undertale's Soundtrack DLC
  depot), so they download/update with the game and are recorded in its appmanifest.
- Sources: `LuaingStore.sources(for:)` returns the fallback list (`Luie`, `Ryuu`,
  `TwentyTwo Cloud`, `Sushi`, `Skyflare`) plus `Hubcap` when a Hubcap API key is saved
  (`LuaingKeychain`); the game sheet has an Auto/source picker. `downloadLuaPackAuto`
  tries the preferred source + a configured Hubcap key + fallback sources, saving the
  source that worked. Luaing Settings has a free **Google Drive cloud saves** section:
  `LuaingGoogleAuthServer` opens Google OAuth in `SFSafariViewController` with a
  loopback listener (`http://localhost:<port>/callback`, PKCE + state, CloudRedirect's
  clasp client), exchanges the code, writes plaintext `google_tokens.json`
  (`access_token`, `refresh_token`, `expires_at`) and `provider = "gdrive"` +
  `token_paths.gdrive` in CloudRedirect's `config.json` under Wine's
  `AppData/Roaming/CloudRedirect`, then installs BetterSteamTools + `cloud_redirect.dll`
  (digest checked when published) and sets `[cloud] enabled = true` in
  `opensteamtool.toml`. The optional paid **LuaCloud** section still fetches an `lc_…`
  key from `/api/luacloud` and writes `s3_credentials.json` with provider `s3`.
  Hubcap key and cloud enable/disable controls live in Luaing Settings; Steam must be
  restarted after enabling/disabling. In addition, the game page's cloud section for a
  Luaing-added game uses Google Drive directly (Valve refuses Cloud uploads for apps the
  account does not own): `LuaingGoogleDrive.swift` stores each save under the user's Drive
  `Madeira Cloud Saves/<accountId>/<appId>` folder with the Steam Cloud path/SHA-1 in
  `appProperties`, and `SteamOwnedLibrary` routes that game's listing/download/upload
  through it using the same comparison, conflict, and backup flow. The section is headed
  **Google Drive cloud saves** and asks to connect Drive if it is not connected.
  Drive files are flat in the `Madeira Cloud Saves` folder with account/app/path
  in `appProperties`; the root folder id is cached in Application Support and file ids
  in memory, startup auto-sync skips Luaing games (they sync on page open / before Play),
  and 403/429 quota answers back off and show a retry hint, keeping the shared OAuth
  project's per-minute query quota low.
- Updates: `SteamOwnedLibrary.refreshLibrary` calls `LuaingStore.refreshAddedGames()`
  automatically (throttled once per game per 24h because LuaTools caps the standard
  manifest endpoint); manual **Check for updates** forces it. For an installed Luaing
  game, `SteamOwnedLibrary.updateAvailable` compares the current appmanifest depot
  manifests with the saved Luaing manifest IDs, so a changed LuaTools manifest shows
  the normal Steam **Update** badge/button in Stores → Steam and downloads through the
  same native path.
- Upstream hooks are minimal: `NewLook.swift` (`NewLookTab.luaing`, title Luaing,
  symbol `key.horizontal`, step ring; tab order is Library, Stores, Downloads,
  Settings, Hydra, Luaing, Search so Hydra/Luaing sit in the system More section),
  `Library.swift` (`luaingPath`, iOS 18 Tab, `.luaing` stack/path),
  `LuaingStore.addedGames` / `LuaingViews` (when the search field is empty the Luaing
  tab lists every added LuaTools game and opens the same `LuaingGameSheet` on tap),
  `DepotDownloader.swift` (empty-by-default override depot
  keys/manifests for Luaing only; normal downloads unchanged),
  `SteamOwnedLibrary.swift` (`listed` merges `LuaingLibrary.shared.ownedGames()`,
  `luaingDidChange()` refresh, and `run(_:)` uses the saved Luaing `SteamAppInfo`,
  keys and manifests instead of Steam licences when the app was added by Luaing),
  `ContentView.swift` (before the Madeira Dock branch, a Luaing game patches and ensures
  BetterSteamTools via `LuaingClient.patchOpenSteamToolForDock()` /
  `ensureBetterSteamTools()`, switches the Steam client to November 2026 when the
  installed client lacks BetterSteamTools patterns, and stays on the Dock path; an old
  direct-start entry is reset by `LuaingLaunch.prepareDockStart`),
  `SteamRuntime.swift` (`reseedKeeps` preserves BetterSteamTools, CloudRedirect,
  `depotcache` and `opensteamtool` files across a client switch),
  `build/dock-patches/0021-dock-load-opensteamtool.patch` (dockhost loads
  `OpenSteamTool.dll` from the Steam folder before its own `steamclient64.dll`
  load and waits up to 20s for `opensteamtool\main.log` to say init complete, so
  hooks are ready before Dock starts the session; patch stack still applies on the
  pinned `.madeira-patches` submodule via the updated `apply.sh`),
  `SteamGames.swift` (`SteamCloudSection` shows Google Drive wording and connection
  hint for Luaing games), and `project.pbxproj` registration of the five SwiftLuaing files.
  `LuaingClient.patchOpenSteamToolForDock()` binary-patches BetterSteamTools v1.1.1 in
  two places: `IsSteamHost()` so its DllMain starts inside `dockhost.exe`, and
  `GetActiveUser()` so it returns the active account with `Universe = "Public"` even
  though Dock only publishes `ActiveProcess\ActiveUser`. That lets OpenSteamTool's
  existing SteamStub AppTicket forge read cached `userdata/<id>/config/localconfig.vdf`
  apptickets; previously it failed with SteamStub exit code 54. A legacy temporary test
  patch layout is upgraded in place. `SteamRuntimeFiles` September and November package
  lists also include Valve's `bins_codecs_win64` and `bins_misc_win64` packages (the
  loose `libavcodec-62`/`libavutil-60`/`libpyrowave-shared-1`/`libusb-1.0` DLLs that
  `steamui.dll`/`video64.dll` import); `LuaingClient.steamUICodecsInstalled()` and
  `installSteamCodecPackages()` repair an existing prefix if those are missing.
  The fork-only `tests/host/check-luaing.py` static check asserts the expected endpoints,
  library registration and minimal hooks.

## Game bring-up diagnostics, anti-tamper and MGSV findings (2026-12-28)

Use this workflow for upcoming games that launch, render 0 frames and stop, especially
clean exits before a window.

### Full diagnostic env surface

Per-game config (game page -> Advanced -> This game's config) or `madeira.cfg` lines used
for the deep MGSV runs:

```text
env.MADEIRA_TERM_TRACE = 1
env.MADEIRA_BLOCK_RING = 1
env.MADEIRA_BLOCK_RING_FIRST = 1
env.MADEIRA_BLOCK_RING_SAMPLE = 1
env.MADEIRA_FEX_BRANCH_HISTORY = 1
env.MADEIRA_EC_EXIT_PROBE = 1
env.MADEIRA_FILE_TRACE = 1
env.MADEIRA_FILE_TRACE_LIMIT = 30000
env.MADEIRA_IMAGE_PATCH_TRACE = 3
env.MADEIRA_CTX_CPU_AREA = 2
env.MADEIRA_EC_HOOK_TRACE = 0
env.MADEIRA_FREE_DELAY_MS = 2000
env.MADEIRA_JIT_DUMP = 0
env.MADEIRA_WAIT_CHILDREN = 1
exe-window-mb = 176
env.SteamAppId = 287700
env.SteamGameId = 287700
env.SteamAppPath = C:\Hydra\METAL GEAR SOLID V_ THE PHANTOM PAIN\METAL GEAR SOLID V
```

What each gives you:
- `MADEIRA_FILE_TRACE` + `FILE_TRACE_LIMIT`: guest opens/attribute queries (`[file-trace]`,
  `[last-files]`); proves which data/INI/DLL files were read and which were missing.
- `MADEIRA_BLOCK_RING` / `BLOCK_RING_FIRST` / `BLOCK_RING_SAMPLE`: FEX translated-block
  history (`[block-ring]`). `FIRST` records first translations so shutdown loops do not
  overwrite the path; `SAMPLE` dumps busy-thread samples. `MADEIRA_BLOCK_RING_FIRST=1`
  still only gives addresses unless the last 128 blocks are dumped as bytes.
- `MADEIRA_TERM_TRACE` / `FEX_BRANCH_HISTORY`: exit/unwind trace, `[term-stack]`,
  `[term-hooks]`, `[guest-edge]`, `[guest-path]`, `[guest-insn]`, and last branch source
  bytes. Useful for clean exits, but `[term-stack]` is unreliable for native ARM64EC exits
  and pooled addresses need the `[jit-pool]` map to attribute to modules.
- `MADEIRA_EC_EXIT_PROBE`: `[crashmailer-exit-probe]` logs `PostQuitMessage`,
  `PostMessage(WM_QUIT)`, `PostThreadMessage(WM_QUIT)`, `WM_DESTROY`, `DestroyWindow`,
  exception ring and last blocks. Note this logs only selected events; a game can exit
  via CRT `exit(0)` without any MessageBox/PostQuitMessage.
- `MADEIRA_IMAGE_PATCH_TRACE=3`: logs successful guest `VirtualProtect`/image patches
  (`[image-patch]`, `[prot-img]`), useful to see hooks/relocations. FEX's own SMC trap
  protects use a direct syscall path and do not appear in this trace.
- `MADEIRA_FLIGHT_CHANNELS = trace+dxgi,trace+d3d11,warn+dxgi,warn+d3d11` was tried; it
  reported `nothing recorded`, because DXMT logs through its own logger /
  `__wine_dbg_output`, not Wine's `dxgi`/`d3d11` channels. DXMT `info:`/`err:` lines are
  always visible in the log; `[present] ml1175` is an unconditional DXMT swapchain
  constructor line and its absence proves no swapchain was created. Use
  `DXMT_LOG_LEVEL`/`MADEIRA_FLIGHT_GPU` for DXMT-specific tracing instead.
- `MADEIRA_GUEST_LOG=all` + `MADEIRA_GUEST_LOG_LIMIT=3000` only mirrors guest writes to
  `*.log`/`output_log.txt`; it does not capture raw stdout/stderr or SteamAPI printf
  output. Guest stdout/stderr can be merged into `madeira-log.txt`, but not reliably
  captured as separate streams without `MADEIRA_STDOUT_PIPE=1` (which needs a draining
  reader).
- `env.SteamAppId` / `SteamGameId` in the game's own config override the built-in fixed
  identity (Thumper/356400 for MGSV) because `WineProcessBridge.m` exports `madeira.cfg`
  lines, then game `MADEIRA_CFG_GAME` lines (game wins). However, several pre-launch
  choices (Steam fixed identity, Epic id, Delphi x87, Unity display path) read only
  `madeira.cfg` unless `env.MADEIRA_GAME_LINE_FIRST=1` is set. Putting
  `env.SteamAppId=287700`, `env.SteamGameId=287700`, `env.SteamAppPath=...` in the game
  config did reach the game; it was not the MGSV exit cause.
- `MADEIRA_NATIVE_MSVCR=1` (builtin vs native msvcr110 shim) was identified as an untested
  candidate, not the cause of the MGSV issue.

### Where logs live and what to read

- The full per-launch session log is a hard link at
  `Documents/logs/<exe>-<yyyy-MM-dd_HH-mm-ss>.txt`; view/copy it from Files -> On My
  iPhone -> Madeira -> logs. **Do not rely on inline Player's Report / pasted logs**: they
  truncate at ~3 MB before `[guest-log]`/`[term-hooks]`/`[block-ring]`.
- `Documents/madeira-log.txt` is the live log; `madeira-log.prev.txt` is the previous run.
  Share Logs builds a scrubbed zip/text report.
- Read these markers in order:
  - `[game-start]`/`[game-cfg]`: loaded game config and env values.
  - `[game-end]`: exit code, rendered frames, session summary. `exit code 0` + `0 frames`
    means clean early return, not a crash.
  - `[file-trace]`: last files opened/queried.
  - `[vkmt]`: D3DKMT adapter/device calls; `CreateDevice ... -> 0` means D3D11 device was
    created successfully.
  - DXMT `info:`/`err:` and `[present]`: device feature level, `[d3d11-fail]`, swapchain.
  - `[term-trace]`, `[guest-edge]`, `[block-ring]`, `[term-hooks]`, `[exc-ring]`: final
    execution path and module map; `[jit-pool]` gives copy bases for pooled addresses.
- If all faults are `[smc-hot]` / `Handled inline self-modifying code`, they are likely
  handled FEX self-modifying-code events, not the fatal cause. A normal
  `NtTerminateProcess(handle=0, exit_code=0)` followed by CRT/atexit cleanup is a clean
  exit; look earlier for the code path that returned.

### MGSV case study (Steam 287700, EN 1.0.15.4, voices38 repack)

1. Initial launch showed `Disable Mandatory ASLR` MessageBox and `ExitProcess(0)`.
   `voices38.dll` is a PE32+ x64 DLL with preferred `ImageBase` `0x3b400000`; it verifies
   it executes at that exact low base. iOS cannot map below 4 GB, so Madeira maps it high
   (e.g. `0x71f8740000`). Unicorn tests confirmed: base `0x3b400000` passes; any other base
   immediately shows the box and exits; forging PEB/hinst/PE ImageBase or applying
   relocations does not bypass it. Suppressing MessageBoxA/ExitProcess lets the loader
   continue identically, so it is a warning-and-exit gate, not a base-dependent init.
   Workaround: renamed imports in `voices38.dll` (`KERNEL32!ExitProcess -> GetVersion`,
   `USER32!MessageBoxA -> GetFocus`, hints zeroed). Patched copy:
   `/home/ubuntu/IOS/voices38-fixed.dll` (3,959,008 bytes, sha256
   `01efe56bb11aa975e3bfb9d5902263500d2ce215a0bbcf6df99d4cb5e585eedb`). This does not
   touch Wine/FEX and does not conflict with fork-sync; proper support for fixed-base
   sub-4 GB 64-bit DLL execution would be a much larger Wine/FEX subfloor loader change.
2. With patched voices38, MGSV ran ~6-9 s, rendered 0 frames, exited cleanly with
   `NtTerminateProcess(0)` before showing its window. Logs showed the hidden `fox` window
   class, `master/chunk0..4.dat`, `data1.dat`, update data and Goldberg GSE reads, and a
   successful D3D11 device (`[vkmt] CreateDevice ... -> 0 hDevice=0x40000400`, feature
   level 11_0), but no swapchain. Missing DLLs: none. SMC C0000005 faults on
   `mgsvtpp.exe` pages were handled FEX SMC events. Not caused by missing assets, Steam
   identity, CRT shim, or D3D11CreateDevice failure.
3. Root cause: MGSV `fox::gr::dg::CheckModuleHook` (EN 1.0.15.4 VA `0x1402B9BA0`, called
   from `fox::gr::dg::DgDx11::Initialize` `0x1402BA1B0`) enumerates modules with
   `EnumProcessModules` + `GetModuleBaseNameA`, finds `d3d11.dll`, gets its range with
   `GetModuleInformation`, and checks that 97 entries of its D3D11 object's vtable point
   inside that range. On Madeira, Wine reports the original PE base while FEX executes/code
   pointers live in the JIT copy (d3d11.dll reported base `0x71f9490000` size `0x4b0000`,
   JIT copy elsewhere in the pool), so the check fails, renderer init returns false and
   `WinMain` returns 0. Same known issue as ReShade/RenderDoc D3D11 injectors; DXVK passes
   because its objects live inside a module named `d3d11.dll`. References: MGSV modding
   wiki `Attaching_graphics_debuggers` and `mgsv/shards/findings.txt`.
4. Verified working temporary exe patch (EN 1.0.15.4): file offset `0x2B90AB` (VA
   `0x1402B9CAB`), signature `75 2D FF 15 ?? ?? ?? ?? 49 8B 14 FF` -> change the first two
   bytes from `75 2D` to `EB 2D`. Original `mgsvtpp.exe`: 166,521,856 bytes, sha256
   `719b696b35aca3a941be20dc77bdb112d0e6e8b4a58ae0b226fa7ffda4441bc9`; patched copy
   `/home/ubuntu/IOS/mgsvtpp-patched.exe`, sha256
   `0aaf0627466fee6801d6ea035d41de1c039dbda7a358f4a70cf8247052ca88a9`. Other EN/JP
   offsets: EN 1.0.15.3 `0x2B9C2B`, JP 1.0.15.4 `0x2B963B`, JP 1.0.15.3 `0x2B96CB`.
   One-byte patch confirmed on device; game now launches past the check.
5. Full write-up for upstream: `/home/ubuntu/IOS/MGSV-Madeira-report.txt`.
6. Audio/game lag fixed config-only (2026-12-28, verified on device). MGSV's audio runs
   through Wine's builtin FAudio `xaudio2_7` by default; Microsoft's x64 XAudio2 2.7 is
   already linked into `system32` by `WineProcessBridge.m` but `x64-ntdll-file` redirects
   x64 `system32\xaudio2_7.dll` opens to the Wine builtin in `sysx64`, so app-local
   copies and `voices38bk.dll` string hijacks are ignored. Working game config:
   `env.MADEIRA_X64_NTDLL_FILE = 0` (loads the Microsoft DLL from system32),
   `env.MADEIRA_WR_STRIP_NOEXEC = 1` (lets Microsoft XAudio2's `.data` write on its mixed
   16 KB page; otherwise COM init hits `apartment_add_dll couldn't load` and falls back to
   DSound), `env.MADEIRA_FEX_KUSER_INLINE = 2` (huge win: session had 17.3M Mach-exception
   traps on `KUSER_SHARED_DATA` `0x7ffe0000`; inline check removes the trap storm),
   `env.MADEIRA_AUDIO_LEAD_MS = 0`. Logs then show Microsoft `xaudio2_7.dll` (image
   `0x8b000`), no `FAudio_AudioClientThread`, no DSound fallback, and smooth audio/game.
   Published config-only autofix `mgsv-en-1.0.15.4` (commit `1d45c2a`, id in
   `autofix/mgsv/autofix.json`); no game-file or engine changes needed.

### Lessons for upcoming failing games

- First distinguish **crash** from **clean early exit**: `[game-end] exit code 0`, 0 frames,
  no missing DLLs, successful D3D11 device. Do not chase SMC faults if they are logged as
  handled and the run ends via normal CRT `exit(0)`.
- Always capture the full session log from `Documents/logs/`; pasted Player's Reports can
  cut off before the decisive markers.
- For silent exits after D3D11 device creation, check whether DXMT's unconditional
  swapchain constructor line `[present] ml1175` appears. If it does not, init returned
  before swapchain: suspect anti-hook/anti-tamper module-range checks or renderer setup
  failure, not a GPU crash.
- Search the game's modding wiki / ReShade / DXVK issues for known silent-exit checks.
  Common Windows anti-hook check: `EnumProcessModules` + `GetModuleBaseNameA` +
  `GetModuleInformation`, comparing function/vtable addresses with the reported module
  range. This is a systemic Wine/FEX mismatch when code is copied to the JIT pool, not a
  per-game Madeira bug.
- Prefer a generic engine fix: expose the FEX JIT copy range through Wine
  `kernelbase/debug.c` `GetModuleInformation` / `K32GetModuleInformation` (psapi forwards
  it), keep module names/paths unchanged, and check consistency with `VirtualQuery` and
  module enumeration. Alternative is keeping code/vtable targets in the module's reported
  range, which is much harder under iOS W^X/JIT limits. Per-game exe patches/BCD rules are
  only fallback; a native iOS dylib (LiveContainer/bundled IPA) can hook/patch at runtime
  but cannot be dropped next to the exe like a Windows DLL.

## Config and build facts

- `madeira.cfg` `env.NAME=value` lines are exported for Wine; per-game env lines arrive via
  `MADEIRA_CFG_GAME`; native `madeira_cfg_get` reads game config after `madeira.cfg`.
  Swift settings reads normally use `MadeiraConfig.gameValue("env.NAME")` then
  `MadeiraConfig.get("env.NAME")` then the process environment.  The config catalog
  generator recognizes `MadeiraConfig.get("env.NAME")` source reads.
- `app/Madeira/GamepadInput.swift` `beginPadSession` -> `beginPadOutput` runs before the
  wineserver starts; controller refresh calls `madeira_pad_output_set_slot` and active
  changes call `madeira_pad_output_set_active`.
- iOS deployment target: app target 17.0, JIT helper 26.0; SideStore source advertises
  `minOSVersion` 26.0.  Bundle id: `com.willfaust.madeora` (upstream spelling, missing
  second `i`); helpers use `.JITHelper` and `.MemoryHost`.
- Entitlements in `app/Madeira/Madeira.entitlements`: extended-virtual-addressing,
  increased-memory-limit, allow-jit, get-task-allow.  Keep the SideStore `apps.json`
  `appPermissions` in sync with these.
- Submodules `FEX`, `wine`, `dxmt`, `madeira-dock` must be initialized recursive and point
  at their Madeira forks; check submodule `AGENTS.md` files before editing submodule code.
  Build scripts under `tools/build/` and `tools/build-ipa.sh` own the native/toolchain
  steps; `runtime-components.json` input patterns intentionally exclude
  `PadOutput.m`, `GamepadInput.swift`, and `SettingsPages.swift` so app-only edits keep
  upstream runtime cache keys.

## Fork CI, versioning and publishing

The full upstream build is hours long; the fork does not run it.  CI reuses the expensive
artifacts published by the latest successful `willfaust/Madeira` `Build IPA` run, then
builds only the app stage:

- `.github/workflows/fork-build.yml` (`xcode-27`):
  - computes the fork version from upstream `MARKETING_VERSION` in
    `app/Madeira.xcodeproj/project.pbxproj` and the newest `fork-vX.Y.Z` release:
    `patch + 1` above max(upstream, latest fork), build number
    `max(upstream CURRENT_PROJECT_VERSION, minor*100 + patch + 1)`;
  - edits `MARKETING_VERSION` / `CURRENT_PROJECT_VERSION` in
    `app/Madeira.xcodeproj/project.pbxproj` for the runner build (do not commit this
    transient version bump on `main` unless explicitly releasing a source version);
  - runs `tools/build/ci-input-key.sh` to get the runner SDK key;
  - runs `tools/fork-fetch-upstream-artifacts.py <key>`: finds the newest
    `willfaust/Madeira` `Build IPA` run on `main` whose native/runtime artifacts match the
    SDK key, downloads `native-llvm`, `native-fex`, `native-i386` and every runtime
    artifact, extracts them to `toolchains/`, `FEX/build-ios`,
    `app/Madeira/i386-windows` and `.runtime-cache/`, verifies the LLVM cache checksum,
    and stages/verifies runtime components with `MADEIRA_RUNTIME_SDK`;
  - runs `tools/build-ipa.sh` with `MADEIRA_RUNTIME_REUSE=1`,
    `MADEIRA_RUNTIME_SDK=<key>`, `MADEIRA_PLANNED_SDK=<key>`;
  - copies to `dist/release/Madeira-<version>.ipa`, writes `.sha256`, runs
    `python3 tools/build/runtime-components.py ipa <ipa>`, publishes/updates GitHub
    release tag `fork-v<version>` (title `Madeira <version> (sinesterrr fork)`);
  - updates the personal SideStore source with `tools/fork-update-source.py`.
- `.github/workflows/fork-sync.yml`: every 6h or manual dispatch, merges
  `willfaust/Madeira` main into fork main with `git merge -X ours` (conflicts retain the
  fork patch; non-conflicting upstream changes still merge), pushes main, and explicitly
  dispatches `fork-build.yml` when changed (a `GITHUB_TOKEN` push alone would not trigger
  another workflow).  If upstream refactors `PadOutput.m`, `GamepadInput.swift` or
  `SettingsPages.swift`, the kept-ours merge may need manual adaptation and the build may
  fail; no release is published on failure.
- `.github/workflows/fork-retry.yml`: watches completed `Fork Build Madeira` workflow runs.
  If a run is not successful and all jobs executed zero steps (GitHub macOS runner
  capacity cancellation, which may report `cancelled` or `failure`), and its SHA is `main`
  or an ancestor of `main` (so `[skip ci]` doc commits ahead do not block retry), and no
  other `Fork Build Madeira` run is active for current `main`, it dispatches a fresh run on
  `main`, capped at 8 `Fork Build Madeira` runs per SHA.  Real build failures with executed
  steps are never retried.
- The upstream `.github/workflows/build.yml` is disabled in this fork via the Actions API
  (`disabled_manually`) to avoid the multi-hour duplicate native build.  Do not re-enable
  it without a reason; fork builds use `fork-build.yml`.
- `.github/workflows/fork-sync.yml`/`fork-build.yml` own `main` automation.  Local agent
  edits must not push or create releases without an explicit user request; CI builds and
  publishes automatically when the fork owner pushes/syncs.  Do not commit generated
  runtime files, `toolchains/`, `.runtime-cache/`, `FEX/build-ios` artifacts, or staged
  DLLs after local verification.

### Personal SideStore source

- Branch `sidestore` is a separate branch containing only `apps.json`; **never merge it
  into `main`**.  It is the build workflow's backend data for this fork.
- Raw source URL for this fork alone:
  `https://raw.githubusercontent.com/sinesterrr/Madeira/sidestore/apps.json`
- **One combined personal source** lives in `sinesterrr/sidestore`
  (`https://github.com/sinesterrr/sidestore`, local folder `/home/ubuntu/IOS/sidestore`):
  `https://raw.githubusercontent.com/sinesterrr/sidestore/main/apps.json` is the URL to
  add in SideStore and merges both forks.  Its `Update SideStore source` workflow runs
  every 5 minutes + manual dispatch, fetches both forks' `sidestore` branch `apps.json`
  files, merges the app entries/versions, and commits when changed.  Entries are shown
  only when they have at least one version with a real `downloadURL` (no broken entries
  while an IPA is unbuilt).  Display names are plain `iBuilder` and `Madeira`; personal
  fork details and upstream base version (read from fork main `project.yml` /
  `project.pbxproj`) are in `localizedDescription`; SideStore displays the fork release
  version from `versions[0].version` once built.  Keep updating the per-fork `sidestore`
  branch in fork builds; it feeds the combined source.
- Source identifier `com.sinesterrr.madeira.source`, app name `Madeira Fork`, bundle id
  `com.willfaust.madeora`, version entries newest first (up to 5 kept), each with
  `downloadURL` pointing at the `fork-v<version>` release asset
  `Madeira-<version>.ipa`, `size`, `sha256`, `buildVersion`, `minOSVersion` `26.0`, and
  the personal fork description.  GitHub shows a recent-push PR banner for `sidestore`;
  ignore it and do not open/merge a PR.

## Validation

- Run `python3 tests/host/check-pad-output.py` after changing `PadOutput.*`,
  `GamepadInput.swift` or `SettingsPages.swift`.
- `python3 tests/host/check-hunt-pad-output.py` exercises the `MadeiraRumble` methods with
  stand-ins; it skips locally when clang/GCC libobjc is unavailable but must keep its
  extracted method anchors compatible.
- `python3 tests/host/check-config-catalog.py` can fail on this populated checkout due to
  pre-existing upstream catalog drift; verify only that the fork's overlay/row and
  settings wiring remain present.
- `python3 tests/host/check-translations.py` has pre-existing stale-key/format issues in
  upstream; new `Force iPhone rumble` entries must parse and include all six languages.
- Linux cannot build the IPA; do not attempt `tools/build-ipa.sh` here.  Use the GitHub
  workflow and its `xcode-27` runner.  Python tooling can be checked with
  `python3 -m py_compile tools/fork-fetch-upstream-artifacts.py tools/fork-update-source.py`.
- If `fork-fetch-upstream-artifacts.py` is tested locally, remember `stage` writes runtime
  DLLs into `app/Madeira`; restore/clean those tracked working-tree changes afterwards
  (`git restore -- app/Madeira`; remove untracked generated files under `app/Madeira`).

## User requirements and decisions (2026-12-24)

- The owner has a GameSir X5 Lite controller with no vibration motors; iOS still reports
  controller haptics, so game rumble goes to the pad and the iPhone does not vibrate.
  Both personal forks (iBuilder and Madeira) must add an opt-in way to force iPhone
  rumble; on Madeira it is `env.MADEIRA_FORCE_PHONE_RUMBLE` (default off), global via
  Settings > Display and Graphics, with player 1 rumble sent to the iPhone Taptic Engine.
- The fork must automatically merge upstream `willfaust/Madeira` main, keep the patch,
  build the IPA and publish it in the owner's personal SideStore source.
- The owner has no Mac and prefers free options.  Explored Codemagic (free 250 Mac mini
  M2 min/month, Xcode 27.2, long queues) and `xtool` on Linux (still needs Apple ID Xcode
  27.1 `.xip`; cannot handle Madeira's macOS native toolchain).  For now the owner chose
  to keep the GitHub Actions `xcode-27` queue + auto-retry running; no self-hosted Mac
  runner, no Codemagic config, and no paid cloud Mac was set up.
- Keep this `AGENTS.md` in English and up to date with what the fork changed and how its
  automation works.
- `fork-sync.yml` uses `-X ours` for Madeira conflicts so the Force iPhone rumble patch is
  retained; iBuilder's sync instead fails loudly on conflict because its patch touches
  files upstream may also edit.  Both syncs explicitly dispatch their build workflow after
  a changed merge (needed because `GITHUB_TOKEN` pushes do not trigger other workflows).
- `sidestore` branches are intentionally separate from `main`; GitHub's recent-push
  "Compare & pull request" banner for them is normal and should be ignored, not merged
  or opened as a PR.

## Completed work / history

- Local clone created from upstream `willfaust/Madeira` main at `41b8020`
  (`Merge pull request #727 from willfaust/outside-prs-dec24`, 2026-12-24); submodules
  `FEX`, `wine`, `dxmt`, `madeira-dock` initialized shallow at their pinned commits.
  Fork `sinesterrr/Madeira` created via GitHub REST fork API; `origin` points to the fork,
  `upstream` to `willfaust/Madeira`.
- Commit `f3f206b` — `feat: force iPhone rumble option for controllers without motors`:
  implemented `env.MADEIRA_FORCE_PHONE_RUMBLE` in `PadOutput.h/.m`
  (`madeira_pad_output_set_force_phone_rumble`, `_phone` channel mode on slot 0,
  phone `CHHapticEngine`, `g_rumble` teardown/recreate in configure), wired
  `GamepadInput.configuredForcePhoneRumble` -> `beginPadOutput` setter, added the Settings
  toggle/footer, config catalog overlay row, six-language strings, `CONTROLLERS.md` entry,
  and updated `tests/host/check-pad-output.py` (7 `beginPadOutput(` occurrences, phone
  setter, `initAndReturnError:`, `g_force_phone_rumble`).  `check-pad-output.py` passed;
  `check-config-catalog.py` and `check-translations.py` had pre-existing upstream
  drift/failures unrelated to the new entries; `check-hunt-pad-output.py` skipped locally
  because clang/GCC libobjc is unavailable on this Linux host.
- Created the remote `sidestore` branch as an orphan branch containing the personal
  `apps.json` source (`com.sinesterrr.madeira.source`, app `Madeira Fork`, bundle id
  `com.willfaust.madeora`, min OS 26.0, entitlements/privacy strings, empty `versions`
  initially).  The branch contains only `apps.json` and is not merged into `main`.
- Commit `5e2e912` — `ci: fork build, upstream sync and SideStore source update`:
  added `.github/workflows/fork-build.yml`, `fork-sync.yml`, `fork-retry.yml`,
  `tools/fork-fetch-upstream-artifacts.py`, and `tools/fork-update-source.py`.  Also
  disabled upstream `.github/workflows/build.yml` in the fork via the Actions API
  (`disabled_manually`) so pushes do not launch the multi-hour full native build.
- Commit `be3db0e` — `ci: validate and stage reused runtime components`: fixed the artifact
  fetch script to pass `MADEIRA_RUNTIME_SDK` and run
  `runtime-components.py stage all` (not `verify all` before staging); tested locally with
  upstream SDK key `f4d1acaa8ca6770ebfa7` and upstream run `51638942501`: downloaded and
  extracted native LLVM/FEX/i386 + all runtime artifacts, LLVM checksum verified, stage
  passed, then restored/cleaned the staged `app/Madeira` working-tree changes.
- Commit `7d7f2d9` — `ci: retry fork build when runner queue cancels before start`: fixed
  retry workflow condition to trigger when run conclusion is not `success` (GitHub macOS
  queue cancellation can appear as `failure` or `cancelled`), still retrying only when all
  jobs executed zero steps and SHA is still `main`, capped at 8 runs per SHA.
- Commit `ebacc27` — `ci: dispatch fork build after upstream sync`: fixed Madeira
  `fork-sync.yml` to request `actions: write`, compare before/after merge, push main, and
  explicitly `gh workflow run fork-build.yml` when changed (previously the sync did not
  reliably start the build).
- Commit `f3a9dc0` — `docs: add fork AGENTS.md [skip ci]`: added this English guide
  (later updated with the English history above; docs commits use `[skip ci]` so they do
  not start another build).
- Created combined personal SideStore source repo `sinesterrr/sidestore` at
  `/home/ubuntu/IOS/sidestore` (`apps.json`, `merge_sources.py`, `README.md`,
  `.github/workflows/update.yml`); it merges both fork `sidestore` branches every 5
  minutes and is also refreshed directly by both fork build workflows via a
  `SIDESTORE_DEPLOY_KEY` deploy key.  Initial manual workflow dispatch passed.  Later changed app names to plain
  `iBuilder`/`Madeira`, moved fork + upstream-version details into descriptions, and hid
  entries with no version so SideStore never shows an entry without a download URL.
  Fixed both fork retry workflows to allow the queued run SHA to be an ancestor of current
  `main` after `[skip ci]` doc commits.  Add only
  `https://raw.githubusercontent.com/sinesterrr/sidestore/main/apps.json` in SideStore.
- Current state: **Madeira fork release `fork-v0.3.5` published 2026-12-24 19:36 UTC**:
  `Madeira-0.3.5.ipa` (~276.7 MB) + `.sha256`; build run `51647933404` succeeded (~31 min
  after runner acquisition at 19:04:58 UTC).  Fork `sidestore` branch has Madeira `0.3.5`
  (buildVersion `305`) with download URL; combined source shows both iBuilder `0.2.8` and
  Madeira `0.3.5`.  iBuilder `0.2.8` was confirmed working on-device by the owner.
  The central GitHub cron schedule did not fire promptly after creation, so direct
  combined-source refresh from fork build workflows (deploy key + `SIDESTORE_DEPLOY_KEY`
  secret + `merge_sources.py`) was added; cron remains fallback.  Local
  `tests/host/check-pad-output.py` passes; Python tooling passes `py_compile`.

- Hydra tab feature added in `app/Madeira/SwiftHydra/` with only `NewLook.swift`,
  `Library.swift` and `project.pbxproj` touched upstream-side.  Sources + TorBox token are
  configured inside the Hydra tab; TorBox is checked cache-first for magnets and uncached
  entries fall back to direct mobile downloads; direct downloads use the 1-32 worker
  setting; archives (zip/7z/rar/tar) are extracted and deleted with temp/staging cleanup;
  the player picks the `.exe` manually in `ExecutableBrowser`, then the game joins the
  normal Library.
- Hydra release validation (2026-12-27): merged upstream `willfaust/Madeira` 0.3.23
  (`d849f5cf`) into fork main (`53424d9d`) because `fork-fetch-upstream-artifacts.py`
  rejects runtime manifests whose upstream tree no longer matches the fork base.  The
  first build (run `52072030223`) then failed compiling `HydraViews.swift` because
  `HydraFeedDownload` lacked `Identifiable`; fixed in `6d255eb1` (`HydraFeedDownload:
  Codable, Hashable, Sendable, Identifiable`).  Fork Build run `52075432496` succeeded and
  published **`fork-v0.3.24`**: `Madeira-0.3.24.ipa` (291,223,367 bytes) + `.sha256`.
  The fork `sidestore` branch lists `0.3.24` (buildVersion `324`) and the combined
  `sinesterrr/sidestore` source lists iBuilder `0.2.8`, Madeira `0.3.24` and Manic EMU
  `2.1.5`.  GitHub had auto-disabled Actions on the fork (“scale of GitHub Actions
  usage”); the owner manually re-enabled workflows on the Actions page, after which push
  and dispatch worked again.  Hydra has not yet been device-tested.
- Hydra simplification (2026-12-27): user reported downloads failing with “This download
  does not contain a Windows program (.exe).” and asked for download + unzip + keep folder
  only.  Removed the `.exe/.bat/.cmd` check from `HydraDownloadStaging.prepare`, removed
  pending-import/program-picker UI and creation, deleted the `waitingForExe` job state,
  and added a note that downloads are unzipped into `drive_c/Hydra` for manual Madeira
  adding.  Fork Build run `52084726364` succeeded and published **`fork-v0.3.25`**
  (`Madeira-0.3.25.ipa`, 291,172,879 bytes); combined source lists Madeira `0.3.25`
  (buildVersion `325`).
- Hoster resolution (2026-12-27): user's Hydra sources (`hydralinks.cloud/sources/steamrip.json`,
  `hydralinks.cloud/sources/atop-games.json`, `hydralinks.cloud/sources/rexagames.json`,
  `wkeynhk.online/ankergames.json`, `wkeynhk.online/steamgg.json`) mostly link to file
  hoster pages (`bzzhr.to`, `datanodes.to`, `vikingfile.com`, `gofile.io`, `1fichier.com`,
  `megadb.net`, `filekeeper.net`, `pixeldrain.com`, `fileditchfiles.st`); the old direct
  URLSession path downloaded HTML pages instantly or timed out.  Added hoster detection,
  TorBox Web Downloads for TorBox-supported hosters, local FileKeeper and MegaDB
  resolution, HTML-page rejection, and a 120 s feed refresh timeout.  Built and released
  **`fork-v0.3.26`** (`Madeira-0.3.26.ipa`) and **`fork-v0.3.27`**
  (`Madeira-0.3.27.ipa`, 291,248,597 bytes) on 2026-12-27; combined source lists Madeira
  `0.3.27` (buildVersion `327`).  FileDitch remains unsupported; TorBox hosters require a
  connected TorBox token.
- Hydra v2 (2026-12-27): added all-link download versions UI (Torrent/Hoster/Direct +
  TorBox tried/needed vs Direct + source-feed tag), toolbar downloads sheet with
  Pause/Resume/Cancel/Remove, TorBox `/webdl/checkcached` cache-first web downloads,
  background continuation via `SteamDownloadBackground`/`BackgroundRun`, and resumable
  partial direct downloads.  Built and released **`fork-v0.3.28`**
  (`Madeira-0.3.28.ipa`, 291,381,636 bytes) on 2026-12-27; combined source lists Madeira
  `0.3.28` (buildVersion `328`).  Not yet device-tested.

## Native Autofix (2026-12-28)

Fork-only native Swift feature in `app/Madeira/SwiftAutofix/` (no dylib). It is opened
from the **Luaing** tab (Autofix card + toolbar wand button -> `AutofixSettingsSheet`),
not from Settings. Autofix connects a T3 Connect bearer token + fixed thread, sends
`AUTOFIX_ACTION` commands for the selected game, and replies with `AUTOFIX_TOOL_RESULT`; the thread
can launch/stop/wait games, screenshot, read logs, browse/search/read/upload game files,
and edit per-game or global config. Game files only under `drive_c`; engine/Wine/FEX/DXMT
files are never touched.

GitHub-hosted autofixes live under `autofix/` (`index.json`, `<game>/autofix.json`,
`files/`), matching by Steam ID/exe/title and supporting full replacement files, hex
byte edits (`offset`/`expect`/`replace`) for >100 MB files, expected SHA-256 checks,
and config/global config lines. Applying backs originals up to
`drive_c/backups/<GameName>/` with `applied.json`; **Remove autofix** restores them.
T3 test loop: commit+push the autofix, send `refresh_autofixes`/`apply_autofix`, test,
then `remove_autofix` to revert phone files before publishing the final autofix.

Upstream hooks are `LuaingViews.swift` (Autofix card + toolbar button + sheet),
`project.pbxproj` (5 flat `SwiftAutofix/<file>.swift` refs), and one `MadeiraApp.swift`
`.onAppear` call to `AutofixCenter.shared.resumeIfEnabled()` so an enabled session
reconnects after an app restart. Settings no longer has an Autofix page.

`Start Autofix` (or `Save & Connect`) only connects/polls and persists the running state
(`AutofixSettings.enabled`); closing and reopening Madeira resumes polling automatically
(transient connection failures retry instead of turning Autofix off). It keeps the app
alive in the background through `SteamDownloadBackground(source: "Autofix", suffix:
"autofix")` (iOS 26 notch continued processing + BackgroundRun audio fallback).
`Stop Autofix` stops polling, clears the saved running state and ends the background
activity while keeping the token, thread and selected game. `Send begin fixing message`
is a separate manual button; restart/reconnect never sends `[MADEIRA_AUTOFIX_START]`.
The T3 thread cursor is persisted per thread in UserDefaults, so restarting resumes
without skipping new `AUTOFIX_ACTION`s or replaying old ones. The full agent guide for T3 is
`autofix/AGENTS.md` (hard rule: never change engine/Wine/FEX/DXMT; fix game files/config).
`autofix/index.json` is the empty catalog until T3 publishes a game autofix.
