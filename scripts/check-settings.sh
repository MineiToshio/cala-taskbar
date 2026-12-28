#!/bin/zsh
set -eu
cd "$(dirname "$0")/.."

python3 - <<'PY'
from pathlib import Path
import re

root = Path("Sources/Cala")
inventory_path = Path("build/settings-audit/inventory.md")

# The Settings audit classifies each serialized key by its UI or internal owner.
settings = {
    "Settings/GeneralSettings.swift": "language theme",
    "Settings/ModuleSettings.swift": "barEnabled trayEnabled zonesEnabled switcherEnabled switcherReplaceCmdTab",
    "Settings/BarSettings.swift": """
        autoHide attentionEdgeCue iconSize previewDelay previewWidth alignments barOpacity hideNativeDock restoreDockOnQuit
        hideMenuBar restoreMenuBarOnQuit menuBarHiddenIcons
    """,
    "Settings/TraySettings.swift": "trayLayout trayOrder moreColumns monitorBarMetric diskFolders restartAdvice",
    "Settings/WeatherSettings.swift": "weatherUnit weatherLocationMode",
    "Settings/MusicSettings.swift": """
        musicYouTubeEnabled musicEmbeddedEnabled musicEmbeddedKeepReady
        musicFocusPlaylist musicPreferredSource
    """,
    "Settings/NeonSettings.swift": "neonConnected neonNotify",
    "Settings/ProjectsSettings.swift": "projectsNotify preferredCodeEditor",
    "Settings/UsageSettings.swift": """
        usageEnabled usageClaudeEnabled usageCodexEnabled usageClaudeConfigDir usageCodexHome
        usageClaudeStatusLine usageAlertsEnabled usageAlertThreshold
    """,
    "Settings/SupportSettings.swift": "crashReports relaunchOnCrash updateChecks updateAutoInstall",
    "Zones/ZonesSettingsPane.swift": "zonesActivation zonesGap zonesLayoutStrip zonesStatusItem",
    "CalendarViews.swift": "calendarEnabled calendarJoinEnabled calendarDays calendarExcludedIDs",
    "MailViews.swift": "mailLoadsRemoteImages",
}
other_ui = {
    "WeatherService.swift": "weatherCity",
    "Model.swift": "pinned order",
    "ProjectsService.swift": "projectsPinned projectsSnoozed",
    "Cleanup.swift": "cleanupProjectFolders",
    "Zones/ZoneEditor.swift": "zonesEditorGrid",
}
internal = {
    "ModuleRegistry.swift": "modulesChosen",
    "MusicService.swift": "musicEmbeddedSignedIn",
    "WeatherService.swift": "weatherDevicePlace",
    "TrayLayout.swift": "diskEnabled monitorEnabled",
    "DockControl.swift": "dockBackupSaved dockOverridePending dockBackupAutohide dockBackupDelay dockBackupNoBouncingSaved dockBackupNoBouncing",
    "MenuBarControl.swift": "menuBarBackupSaved menuBarBackupOption menuBarBackupHide menuBarBackupFullscreen menuBarIconBackupV2",
}

def fail(message):
    raise SystemExit(f"FAIL settings audit: {message}")

def keys_in(owners):
    keys = set()
    for file, names in owners.items():
        source = (root / file).read_text()
        for key in names.split():
            if key in keys:
                fail(f"{key} is listed more than once")
            prefix = r"!" if file == "TrayLayout.swift" else r"\bconfig\."
            if not re.search(rf"{prefix}{key}\b", source):
                fail(f"{key} has no config reference in {file}")
            keys.add(key)
    return keys

direct = keys_in(settings)
external = keys_in(other_ui)
hidden = keys_in(internal)
all_keys = direct | external | hidden
coding_block = (root / "Config.swift").read_text().split("enum CodingKeys", 1)[1].split("}", 1)[0]
serialized = set(re.findall(r"\b\w+\b", coding_block.split("{", 1)[1])) - {"case"}
if (len(direct), len(external), len(hidden), len(all_keys)) != (57, 7, 16, 80):
    fail("expected 80 keys: 57 in Settings, 7 elsewhere in the UI, and 16 internal")
if all_keys != serialized:
    fail(f"CodingKeys differ from audited keys: {sorted(all_keys ^ serialized)}")

if inventory_path.is_file():
    index = inventory_path.read_text().split("## Índice de Config.swift", 1)[1].split("## Capturas", 1)[0]
    sections = re.split(r"^### .*\n", index, flags=re.MULTILINE)[1:]
    inventoried = [set(re.findall(r"^\| `(\w+)` \|", section, flags=re.MULTILINE)) for section in sections]
    if inventoried != [direct, external, hidden]:
        fail("inventory.md classifications differ from their current owners")

for file in settings:
    source = (root / file).read_text()
    for key in external | hidden:
        if re.search(rf"\bconfig\.{key}\b", source):
            fail(f"{file} directly references {key}, which belongs outside Settings")

print("PASS settings audit: 80/80 keys (57 Settings, 7 other UI, 16 internal)")
details = (root / "Settings/SettingsDetails.swift").read_text()
integrations = re.search(r"static let integrations: \[Self\] = \[([^]]+)\]", details)
expected_integrations = {"mail", "tasks", "calendar", "usage", "github", "vercel", "neon", "sentry"}
entries = re.findall(r"\.(\w+)", integrations[1]) if integrations else []
if len(entries) != len(expected_integrations) or set(entries) != expected_integrations:
    fail("expected distinct GitHub, Vercel, Neon and Sentry entries alongside existing integrations")
home = details.split("var home: SettingsPane", 1)[1].split("var title:", 1)[0]
routes = {pane: set(re.findall(r"\.(\w+)", cases))
          for cases, pane in re.findall(r"case ([^:]+): \.(\w+)", home)}
expected_tray_home = {"cpuMemory", "disk", "weather", "music", "projects", "user"}
if routes != {"integrations": expected_integrations, "tray": expected_tray_home}:
    fail("detail pages must return to their respective home panes")

tray = (root / "Settings/TraySettings.swift").read_text()
tray_routes = tray.split("private func detailForItem", 1)[1].split("private func itemCaption", 1)[0]
expected_tray_routes = {
    "traySystem": "cpuMemory", "trayDisk": "disk", "trayWeather": "weather", "trayMusic": "music",
    "trayProjects": "projects", "trayNeon": "neon",
    "trayMail": "mail", "trayTasks": "tasks", "trayUsage": "usage", "trayUser": "user",
}
if dict(re.findall(r"case (\w+): \.(\w+)", tray_routes)) != expected_tray_routes:
    fail("expected all ten configurable Tray items to open their detail pages")
if not re.search(r"case \.user: LoginFocusSetting\(\)", details):
    fail("the User detail page must contain the login-focus setting")
login_focus = details.split("private struct LoginFocusSetting", 1)[1].split("private var row:", 1)[0]
if not re.search(r'Card \{\n([ \t]+)if showsHelperControls \{\s*row\b.*?^\1\} else \{\s*'
                 r'Text\(tx\("[^"\n]+",\s*"[^"\n]+"\)\)',
                 login_focus, re.MULTILINE | re.DOTALL):
    fail("the User detail page must show an explanation when helper controls are unnecessary")
if not re.search(r"if detail != \.user && !ModulePlan\.effective\(modules\)\.tray \{\s*"
                 r"TrayDependencyCard\(store: store\)\s*InactiveSettingsNote\(\)", details):
    fail("the User detail page must omit the Tray dependency and inactive messages")
print("PASS settings audit: User has content with and without helper controls and is independent of Tray")
tray_rows = tray.split("private func itemList", 1)[1].split("private func detailForItem", 1)[0]
if re.search(r"\b(LoginFocusSetting|userRowHeight)\b", tray) or re.search(r"\btrayUser\b", tray_rows):
    fail("User must use the same Tray row layout as the other items")
if not re.search(r"case \.neon: NeonSettings\(store: store\)", details):
    fail("the Neon detail page must open Neon Settings")
print("PASS settings audit: 8 integration detail routes and 10 Tray detail routes, including Neon and User")
layout = (root / "TrayLayout.swift").read_text()
for item in ("Weather", "Music"):
    if not re.search(rf'TrayItemInfo\(id: tray{item},[^\n]*\n[^\n]*defaultPlace: \.hidden\)', layout):
        fail(f"{item} must default to Hidden")
print("PASS settings audit: Weather and Music default to Hidden")

PY

plan=Sources/Cala/TrayServicePlan.swift
if /usr/bin/grep -E '^[[:space:]]*import ' "$plan" | /usr/bin/grep -qv '^import Foundation$'; then
    print -u2 "FAIL $plan must only import Foundation"
    exit 1
fi

out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
mkdir "$out/config"
cat > "$out/AppPaths.swift" <<'SWIFT'
import Foundation
enum AppPaths {
    static let supportDirectory = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
}
SWIFT
swiftc -O -module-cache-path "${CALA_MODULE_CACHE:-$out/modules}" -o "$out/cala-settings-tray" \
    Sources/Cala/{TrayOrder,TrayLayout,Config,ModulePlan,WeatherCore,CalendarText}.swift \
    "$out/AppPaths.swift" "$plan" Checks/SettingsTray/main.swift
"$out/cala-settings-tray" "$out/config"
