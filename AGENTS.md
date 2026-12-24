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
  capacity cancellation, which may report `cancelled` or `failure`), it dispatches a fresh
  run for the same still-`main` SHA, capped at 8 `Fork Build Madeira` runs per SHA.  Real
  build failures with executed steps are never retried.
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
  into `main`**.
- Raw source URL:
  `https://raw.githubusercontent.com/sinesterrr/Madeira/sidestore/apps.json`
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
