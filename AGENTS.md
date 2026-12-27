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
- `app/Madeira/SwiftHydra/HydraStore.swift`: source list/JSON feed cache (ETag, 64 MB max),
  small metadata cache (max 1500 entries), TorBox connection state; legacy `imports.json`/
  import records remain in the model but the downloader no longer creates pending imports.
- `app/Madeira/SwiftHydra/HydraViews.swift`: the Hydra tab (download button next to the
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
