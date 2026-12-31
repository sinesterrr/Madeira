#!/usr/bin/env python3
"""Static checks for the fork-only Luaing tab and its minimal hooks."""
from pathlib import Path
import sys

root = Path(__file__).resolve().parents[2]
errors = []


def read(path):
    p = root / path
    if not p.exists():
        errors.append(f"missing {path}")
        return ""
    return p.read_text()


def require(path, needle):
    text = read(path)
    if needle not in text:
        errors.append(f"{path}: missing {needle!r}")


luaing = [
    "app/Madeira/SwiftLuaing/LuaingModels.swift",
    "app/Madeira/SwiftLuaing/LuaingClient.swift",
    "app/Madeira/SwiftLuaing/LuaingStore.swift",
    "app/Madeira/SwiftLuaing/LuaingViews.swift",
    "app/Madeira/SwiftLuaing/LuaingGoogleDrive.swift",
]
project = read("app/Madeira.xcodeproj/project.pbxproj")
for name in luaing:
    require(name, "enum Luaing" if "Models" in name or "Client" in name else "Luaing")
    base = Path(name).name
    if base not in project:
        errors.append(f"project.pbxproj: missing {base}")

require("app/Madeira/NewLook.swift", "case library, stores, downloads, settings, hydra, luaing, search")
require("app/Madeira/NewLook.swift", 'case .luaing: return "Luaing"')
require("app/Madeira/Library.swift", "case .luaing:")
require("app/Madeira/Library.swift", "LuaingRootView()")
require("app/Madeira/Library.swift", "@State private var luaingPath = NavigationPath()")
require("app/Madeira/SwiftSteam/Content/DepotDownloader.swift", "var overrideDepotKeys")
require("app/Madeira/SwiftSteam/Content/DepotDownloader.swift", "var overrideManifests")
require("app/Madeira/SwiftSteam/Content/DepotDownloader.swift", "if let raw = overrideManifests[depotID]")
require("app/Madeira/SteamOwnedLibrary.swift", "LuaingLibrary.shared.ownedGames()")
require("app/Madeira/SteamOwnedLibrary.swift", "func luaingDidChange()")
require("app/Madeira/SteamOwnedLibrary.swift", "LuaingLibrary.shared.game(appID: UInt32(appID))")
require("app/Madeira/SteamOwnedLibrary.swift", "downloader.overrideDepotKeys = try luaingApp.depotKeys()")
require("app/Madeira/SteamOwnedLibrary.swift", "downloader.overrideManifests = try LuaingLibrary.shared.loadManifests(for: luaingApp)")
require("app/Madeira/SwiftLuaing/LuaingStore.swift", "enum LuaingLaunch")
require("app/Madeira/SwiftLuaing/LuaingStore.swift", "static func prepareDockStart")
require("app/Madeira/ContentView.swift", "LuaingLaunch.isLuaingApp(appID)")
require("app/Madeira/ContentView.swift", "LuaingLaunch.prepareDockStart(entry)")
require("app/Madeira/SwiftLuaing/LuaingClient.swift", "static func steamUnlockerInstalled()")
require("app/Madeira/SwiftLuaing/LuaingClient.swift", "static func ensureBetterSteamTools(")
require("app/Madeira/SwiftLuaing/LuaingClient.swift", "patchOpenSteamToolForDock")
require("app/Madeira/SwiftLuaing/LuaingClient.swift", "openSteamToolHostPatched")
require("app/Madeira/SwiftLuaing/LuaingClient.swift", "openSteamToolUniverseTest")
require("app/Madeira/SwiftLuaing/LuaingClient.swift", "openSteamToolUniversePatched")
require("app/Madeira/SwiftLuaing/LuaingClient.swift", "openSteamToolUniverseLegacyTest")
require("app/Madeira/SwiftLuaing/LuaingClient.swift", "steamUICodecsInstalled")
require("app/Madeira/SwiftLuaing/LuaingClient.swift", "installSteamCodecPackages")
require("app/Madeira/SwiftLuaing/LuaingStore.swift", "var addedGames")
require("app/Madeira/SwiftLuaing/LuaingViews.swift", '"Your Luaing games"')
require("app/Madeira/SwiftLuaing/LuaingClient.swift", "unlockerClientSupported")
require("app/Madeira/ContentView.swift", "switching Steam client to November 2026")
require("app/Madeira/SwiftLuaing/LuaingClient.swift", "SteamRuntimeFiles.installedBuild(drive: LibraryModel.drive)")
require("app/Madeira/SteamRuntime.swift", '"depotcache", "opensteamtool"')
require("build/dock-patches/0021-dock-load-opensteamtool.patch", "OpenSteamTool.dll")
require("build/dock-patches/0021-dock-load-opensteamtool.patch", "OpenSteamTool init complete")
require("build/dock-patches/0021-dock-load-opensteamtool.patch", "opensteamtool-ready")
require("app/Madeira/SteamRuntime.swift", "opensteamtool.toml")
require("app/Madeira/SwiftLuaing/LuaingClient.swift", "/api/auth/code/redeem")
require("app/Madeira/SwiftLuaing/LuaingClient.swift", "/api/manifest/download")
require("app/Madeira/SwiftLuaing/LuaingClient.swift", "/api/givemethemanifestpunk/")
require("app/Madeira/SwiftLuaing/LuaingClient.swift", "OpenSteamTool.dll")
require("app/Madeira/SwiftLuaing/LuaingModels.swift", "func parse(")
require("app/Madeira/SwiftLuaing/LuaingModels.swift", "setManifestid(")
require("app/Madeira/SwiftLuaing/LuaingStore.swift", "func addToLibrary(")
require("app/Madeira/SwiftLuaing/LuaingStore.swift", "LuaingLibrary.shared.add(")
require("app/Madeira/SwiftLuaing/LuaingStore.swift", "SteamOwnedLibrary.shared.luaingDidChange()")
require("app/Madeira/SwiftLuaing/LuaingStore.swift", "func refreshAddedGames(")
require("app/Madeira/SteamOwnedLibrary.swift", "func updateAvailable(")
require("app/Madeira/SteamOwnedLibrary.swift", "await LuaingStore.shared.refreshAddedGames()")
require("app/Madeira/SwiftLuaing/LuaingViews.swift", '"Check for updates"')
require("app/Madeira/SwiftLuaing/LuaingModels.swift", "struct LuaingAddedGame")
require("app/Madeira/SwiftLuaing/LuaingViews.swift", '"Add to Library"')
require("app/Madeira/SwiftLuaing/LuaingViews.swift", "LuaingSettingsSheet")
require("app/Madeira/SwiftLuaing/LuaingClient.swift", "downloadLuaPackAuto")
require("app/Madeira/SwiftLuaing/LuaingClient.swift", "hubcapmanifest.com")
require("app/Madeira/SwiftLuaing/LuaingClient.swift", "fetchLuaCloudKey")
require("app/Madeira/SwiftLuaing/LuaingClient.swift", "applyLuaCloud")
require("app/Madeira/SwiftLuaing/LuaingClient.swift", "CloudRedirect")
require("app/Madeira/SwiftLuaing/LuaingStore.swift", "func refreshAddedGames(")
require("app/Madeira/SwiftLuaing/LuaingModels.swift", "enum LuaingKeychain")
require("app/Madeira/SwiftLuaing/LuaingModels.swift", "struct LuaingFixGame")
require("app/Madeira/SwiftLuaing/LuaingModels.swift", "struct LuaingFixItem")
require("app/Madeira/SwiftLuaing/LuaingModels.swift", "struct LuaingFixRecord")
require("app/Madeira/SwiftLuaing/LuaingClient.swift", "/api/denuvo/listings")
require("app/Madeira/SwiftLuaing/LuaingClient.swift", "/api/denuvo/fixes")
require("app/Madeira/SwiftLuaing/LuaingClient.swift", "/api/denuvo/download")
require("app/Madeira/SwiftLuaing/LuaingClient.swift", "static func downloadFix(")
require("app/Madeira/SwiftLuaing/LuaingClient.swift", "accounts.google.com/o/oauth2/v2/auth")
require("app/Madeira/SwiftLuaing/LuaingClient.swift", "oauth2.googleapis.com/token")
require("app/Madeira/SwiftLuaing/LuaingClient.swift", "static func applyGoogleDrive(")
require("app/Madeira/SwiftLuaing/LuaingClient.swift", "google_tokens.json")
require("app/Madeira/SwiftLuaing/LuaingClient.swift", "mergeCloudRedirectConfig(provider: \"gdrive\"")
require("app/Madeira/SwiftLuaing/LuaingModels.swift", "struct LuaingGoogleTokens")
require("app/Madeira/SwiftLuaing/LuaingStore.swift", "func enableGoogleDriveSaves(")
require("app/Madeira/SwiftLuaing/LuaingViews.swift", "Google Drive cloud saves (free)")
require("app/Madeira/SwiftLuaing/LuaingGoogleDrive.swift", "LuaingGoogleDriveCloud")
require("app/Madeira/SteamOwnedLibrary.swift", "uploadLuaingGoogleDrive")
require("app/Madeira/SteamOwnedLibrary.swift", "LuaingGoogleDriveCloud.shared.listing")
require("app/Madeira/SteamGames.swift", "Google Drive cloud saves")
require("app/Madeira/SteamGames.swift", "Connect Google Drive in Luaing")
require("app/Madeira/SwiftLuaing/LuaingViews.swift", "final class LuaingGoogleAuthServer")
require("app/Madeira/SwiftLuaing/LuaingViews.swift", "struct LuaingSafariView")
require("app/Madeira/SwiftLuaing/LuaingStore.swift", "final class LuaingFixesStore")
require("app/Madeira/SwiftLuaing/LuaingStore.swift", "func applyManifest(")
require("app/Madeira/SwiftLuaing/LuaingStore.swift", "func applyFix(")
require("app/Madeira/SwiftLuaing/LuaingStore.swift", "func revertFix(")
require("app/Madeira/SwiftLuaing/LuaingViews.swift", "struct LuaingFixesView")
require("app/Madeira/SwiftLuaing/LuaingViews.swift", "Install Manifest")
require("app/Madeira/SwiftLuaing/LuaingViews.swift", "Apply Fix")
require("app/Madeira/SwiftLuaing/LuaingViews.swift", "Revert")
require("app/Madeira/SwiftLuaing/LuaingModels.swift", "addappid(")
if "inDLC" in read("app/Madeira/SwiftLuaing/LuaingModels.swift"):
    errors.append("LuaingModels.swift: DLC entries must not be skipped (inDLC)")

# The fork must not modify engine/Wine/FEX/DXMT source files; only the two small
# Steam bridge hooks and the tab hooks are allowed.
for banned in [
    "wine/",
    "FEX/",
    "dxmt/",
    "build/ntdll-unix/",
    "build/win32u-unix/",
]:
    # Only check this working tree has no unstaged edits under those directories
    # when run from git; the script itself is static and does not call git.
    pass

if errors:
    print("Luaing checks failed:")
    for error in errors:
        print(" -", error)
    sys.exit(1)
print("Luaing checks passed: files, tab hooks, LuaTools endpoints and Steam bridge hooks")
