# Configuration

In Settings, use **General** for the four module switches, language, login and the shared theme. **Zones**, **Taskbar**, **Window switcher** and **Tray** hold their own settings. **Integrations** contains **Mail**, **Tasks**, **Calendar**, **Claude & Codex**, **GitHub**, **Vercel**, **Neon** and **Sentry**. **Permissions** and **Help and diagnostics** have their own sidebar rows. These destinations stay available when modules are off. In **Tray**, drag item handles within or between **In the bar**, **In More** and **Hidden**. Drops work in the first slot and in empty groups. Rows with chevrons open a detail page with a back button. In **Tray → Projects**, choose your editor, manage failure alerts, or follow **Connections** to Integrations. Cala reuses your GitHub CLI session and stores validated Vercel and Sentry tokens in the macOS Keychain through its Keychain helper, so opening these settings, testing the connection and updating Cala never ask for your Mac password.

File: `~/Library/Application Support/Cala/config.json`. Created on first run and saved automatically whenever something changes in the Settings window or the quick menu. Saves use atomic replacement and write every key below in alphabetical order; optional values that are unset are left out. Missing or mistyped keys fall back individually to defaults, so valid settings survive a bad field, and keys Cala does not know are ignored and not written back. Numeric settings are clamped to the ranges below (`iconSize`, `previewDelay`, `previewWidth`, `barOpacity`, `zonesGap`; a non-finite number becomes the default); the Dock backup values are never clamped. A value outside its allowed set (`language`, `zonesActivation`, `crashReports`, `monitorBarMetric`, `usageAlertThreshold`, `moreColumns`, `calendarDays`, `weatherUnit`, `weatherLocationMode`) goes back to its default, and Cala logs `config: invalid fields replaced with defaults` to `debug.log`; an unknown `musicPreferredSource` becomes automatic without a log entry. Dates (`projectsSnoozed`) are numbers: seconds since 2001-01-01 00:00 UTC. A file that cannot be decoded at all (not a JSON object) is moved to `config.json.bad`, replacing an earlier one, and defaults are used; if moving it fails, saving is disabled for that run to protect the original. A file that exists but cannot be read is left in place: Cala uses defaults and saves nothing for that run. Normally you never edit it by hand (Settings → Help and diagnostics → Advanced options → Configuration file); if you do, quit Cala normally before editing and reopen it afterward.

| Key | Type | Default | Meaning |
|---|---|---|---|
| `pinned` | array of bundle IDs | Finder, Safari, System Settings (`com.apple.finder`, `com.apple.Safari`, `com.apple.systempreferences`) | Pinned apps (any not installed are skipped) |
| `order` | array of ids | `[]` | Custom icon order set by dragging (ids not listed keep their natural place) |
| `autoHide` | bool | `true` | Hide the bar until the pointer rests at the bottom edge or pushes against it where the pointer stops |
| `language` | string | `"system"` | Interface language: `system`, `en` or `es` (details in [language](#language)) |
| `attentionEdgeCue` | bool | `false` | While the bar is hidden and `autoHide` is on, show a glow at the screen's bottom edge under where the icon of an app asking for attention sits. Has no effect with `autoHide` off |
| `iconSize` | number | `28` | Icon size in points, 20–44 (bar height = size + 20) |
| `previewDelay` | seconds | `0.05` | Hover time before a preview appears (0–0.6) |
| `previewWidth` | number | `420` | Thumbnail width, 300–560 |
| `alignments` | object | `{}` | Display UUID (or numeric display ID) → `"left"` or `"center"`. While several connected displays share a UUID, their overrides use `#1`, `#2`, etc. in arrangement order. A missing override inherits the UUID's alignment, and a missing UUID uses left |
| `theme` | string | `"system"` | `system`, `graphite`, `midnight`, `ocean`, `sunset`, `forest`, `lavender`, `candy`, `snow`. An unknown id behaves as `system` |
| `menuBarHiddenIcons` | array of ids | `[]` | macOS menu bar icons to hide: `wifi`, `battery`, `user`, `input` |
| `menuBarIconBackupV2` | object | `{}` | Original value of each hidden icon (the per-host value, except for `input`; a string representation of the preference value, or `"nil"` when the key did not exist), restored verbatim |
| `restartAdvice` | bool | `true` | Show restart recommendations in the system panel’s Maintenance row |
| `relaunchOnCrash` | bool | `true` | Open Cala again by itself if it crashes or is force-quit (gives up after 3 relaunches in 2 minutes) |
| `crashReports` | string | `"ask"` | What to do when Cala crashed last time: `ask`, `auto` (send without asking) or `never` |
| `updateChecks` | bool | `true` | Once a day, ask GitHub whether there is a newer version (Settings → Help and diagnostics). Off: no checks and no automatic install. See [updates.md](updates.md) |
| `updateAutoInstall` | bool | `false` | When `updateChecks` is on and the install location allows it, install a found update by itself while you are away from the Mac, then restart Cala. Off: you install with one click |
| `hideMenuBar` | bool | `false` | Auto-hide the macOS menu bar everywhere while Cala runs |
| `restoreMenuBarOnQuit` | bool | `true` | Give the menu bar back when Cala quits |
| `menuBarBackupSaved`, `menuBarBackupOption`, `menuBarBackupHide`, `menuBarBackupFullscreen` | internal | `false`, unset, unset, unset | Saved menu bar auto-hide preferences and whether the backup was taken |
| `trayLayout` | object | `{}` | Tray item id → `"bar"`, `"more"` (behind ^) or `"hidden"`. Also set from an item’s right-click menu in the bar or More. Missing ids use their default (see [Tray item ids](#tray-item-ids)): Music (`__t_music`) and Weather (`__t_weather`) start hidden |
| `trayOrder` | array of ids | `[]` | Saved left-to-right order of known tray items. Also set by dragging tray icons in the bar. An omitted item is inserted after its default predecessor when present, and appended otherwise |
| `moreColumns` | integer | `6` | Icons per row in the More panel, 3–10 (the panel is as wide as one row). Another value goes back to 6 |
| `monitorEnabled` | bool | `true` | Legacy visibility fallback for CPU and memory when no explicit placement is saved |
| `monitorBarMetric` | string | `"cpu"` | What the CPU and memory tray item shows while all is well: `"cpu"` or `"memory"` (a problem always wins) |
| `mailLoadsRemoteImages` | bool | `true` | Load remote images in emails (the sender can tell the message was opened) |
| `diskEnabled` | bool | `true` | Legacy visibility fallback for Disk when no explicit placement is saved |
| `diskFolders` | array of paths | `[]` | Extra folders measured in the storage panel (`~` allowed) |
| `cleanupProjectFolders` | array of paths | `[]` | Extra project folders to search in the Free up space window. Add them with **Search for projects in another folder…** in that window's header (the Disk tray panel opens it with **Review and free up space…**) |
| `weatherUnit` | string | `"celsius"` | Set `"fahrenheit"` to display °F |
| `weatherLocationMode` | string | `"automatic"` | Uses the Mac’s approximate location while Weather is enabled. `"manual"` uses a chosen city. An older config with only a saved city starts in manual mode |
| `weatherCity` | object | unset | Manually selected city with its name and coordinates rounded to two decimals |
| `weatherDevicePlace` | object | unset | Last approximate location, rounded to two decimals, with a city name when available. Cala clears it when you choose manual mode or when Location access is denied |
| `barOpacity` | number | `1` | Bar background opacity (1 = solid, 0.2 = very transparent) |
| `hideNativeDock` | bool | `false` | Keep the macOS Dock hidden while the bar runs |
| `switcherEnabled` | bool | `true` | The Switcher module (Option+Tab). Off: no event tap at all, and Cmd+M interception goes with it |
| `switcherReplaceCmdTab` | bool | `false` | Also take over Cmd+Tab |
| `restoreDockOnQuit` | bool | `true` | Give the Dock back when the bar quits |
| `dockBackupSaved`, `dockOverridePending`, `dockBackupAutohide`, `dockBackupDelay` | internal | `false`, unset, unset, unset | Dock backup state and ownership of the override. A missing `dockOverridePending` represents older data. |
| `dockBackupNoBouncingSaved`, `dockBackupNoBouncing` | internal | `false`, unset | The Dock's original `no-bouncing` value (Cala turns it on while the Dock is hidden, because an app asking for attention would otherwise open the hidden Dock). `dockBackupNoBouncingSaved` `false` means nothing was recorded; with it `true`, an unset `dockBackupNoBouncing` means the key did not exist |

Example:
```json
{
  "alignments": { "793B322E-9748-43CF-8A63-BA18283C7D7F": "center" },
  "autoHide": true,
  "barOpacity": 0.82,
  "iconSize": 36,
  "pinned": ["com.apple.finder", "com.google.Chrome", "com.apple.Terminal"],
  "previewDelay": 0.05,
  "previewWidth": 420,
  "theme": "midnight"
}
```

Find an app's bundle ID: `osascript -e 'id of app "Notes"'`.

Not in `config.json`: the login item is registered with SMAppService and managed in System Settings → General → Login Items. Cala's other small preferences live in the app's UserDefaults (domain `local.cala`, or the bundle id set with `CALA_BUNDLE_ID` at build time); see [UserDefaults keys](#userdefaults-keys).

The module keys and the Zones keys are in [Modules and Zones](#modules-and-zones) below.

## Modules and Zones

| Key | Type | Default | Meaning |
|---|---|---|---|
| `modulesChosen` | bool | `false` | The module keys below are final. `false` means Cala has not decided yet: an existing user is migrated (Bar and Tray on, Switcher as previously configured, Zones off) and a first-run user sees the welcome's "What do you want to use?" before any modules start |
| `barEnabled` | bool | `true` | Bar module. Off: no bar, no reserved space, the macOS Dock and menu bar left alone, status item in the menu bar |
| `trayEnabled` | bool | `true` | Tray module. Only effective while the Bar is on (the stored value is kept) |
| `switcherEnabled` | bool | `true` | Switcher module (see the main table) |
| `zonesEnabled` | bool | `false` | Zones module. Off: no event tap or snapping. Settings → Zones and the editor can still load layouts |
| `zonesActivation` | string | `"both"` | How zones mode starts during a window drag: `rightClick`, `shift` or `both`. Any other value becomes `both` |
| `zonesGap` | number | `8` | Space in points left around each snapped window, 0–40 (clamped; a non-number becomes 8) |
| `zonesEditorGrid` | bool | `false` | The zones editor snaps to a 12-division grid as well |
| `zonesLayoutStrip` | bool | `true` | During a zones drag, show the monitor's layouts in a strip at the top; hovering one for about 0.35 s switches that monitor's layout |
| `zonesStatusItem` | bool | `true` | Show Cala's menu-bar icon while Zones is on. Only applies with the taskbar on; with it off the icon always shows, since it is the way into Settings |

Earlier versions stored the zones editor's Linked/Free choice in `config.json`; it now lives per layout in `zones.json` (`mode`). An old value in `config.json` is ignored and dropped on the next save.

The effective set is computed from these: the tray runs only if the bar does. The welcome's answer writes `modulesChosen` and the four module keys; the migration of an existing user writes them too. No existing key was renamed.

The zones themselves (layouts, per-monitor assignment) are not in `config.json`: they live in `~/Library/Application Support/Cala/zones.json`, described in [zones.md](zones.md#storage-zonesjson). A zones file that cannot be decoded is moved to the first unused `zones.json.bad`, `zones.json.bad.1`, etc. before templates are written. If the backup fails, the original is retained and layout saves are disabled for that store.

## Claude & Codex settings

| Key | Type | Default | Meaning |
|---|---|---|---|
| `usageEnabled` | bool | `true` | Master switch of the tray usage indicator (where it appears is set in Tray) |
| `usageClaudeEnabled` | bool | `true` | Show Claude while Claude Code has a credential. The row returns automatically after you sign in again |
| `usageCodexEnabled` | bool | `true` | Show Codex when detected and signed in |
| `usageClaudeConfigDir` | string | `""` | Optional Claude config folder; `~` expands to the current user's home |
| `usageCodexHome` | string | `""` | Optional Codex home folder |
| `usageAlertsEnabled` | bool | `true` | Notify when a quota is low or projected to run out before it resets |
| `usageAlertThreshold` | number | `20` | Remaining percentage that triggers the low-quota notification (10, 15, 20 or 30) |
| `usageClaudeStatusLine` | optional bool | unset (UI shows off) | `true` opts in, `false` authorizes cleanup, and a missing or invalid choice leaves the existing Claude setting alone |

Missing/mistyped fields independently use their defaults. Folder drafts apply on submit, focus loss or leaving the pane, rather than on each keystroke. Empty folder fields use the `CLAUDE_CONFIG_DIR` or `CODEX_HOME` value inherited by Cala, then standard home folders. If your shell profile alone sets a custom folder, enter it in Settings. Credentials remain owned by the CLI/app; sign in there. Settings → Integrations → Claude & Codex (also opened by the gear button next to the widget's title) reports each provider's detection and session status, and how to add a missing one, without displaying secrets.

With Claude Code 2.1.352 or later, Cala can ask Claude Code to renew an existing login when its access token has expired or has five minutes or less left and a refresh token is present. This sends a short “ok” request to Haiku and may count toward usage. Cala waits at least a minute after startup or wake, at least 30 minutes between attempts and two hours after a failure. The last usage reading stays visible with its original update time while renewal runs or waits to retry. After a restart, Cala restores it only when it can match the account and folder. If Cala cannot verify the installed version, open Claude Code to let it refresh your login. If the credential is missing or empty, the row disappears until you sign in.

Cala creates `~/Library/Application Support/Cala/claude-statusline.sh` for the statusLine integration and tracks the installed directory in `claude-statusline-directory`. When Claude runs the command, the script writes readings and its config folder to `claude-usage.json`. Cala displays readings for the selected profile. The Claude config folder must already exist. Before the first edit of an existing `settings.json`, Cala creates `settings.json.mactaskbar.bak` only if absent; an existing backup is never overwritten, including one created by an older app version. Unrelated keys are preserved; key order can change on an actual edit, while slashes remain unescaped. An already-owned statusLine causes no settings or backup write on launch. An existing statusLine is never overwritten. Settings instead shows a command to integrate into the existing script, with its original stdin JSON stored in `input`. Disable removes only the Cala-owned entry, including an exact legacy Cala command. Cala rejects symlinks at the settings or backup filename. It preserves the settings file’s POSIX permissions and stages edits beside it. Invalid JSON is left in place. If the bytes change before replacement, Cala rereads the file and checks ownership again, with up to three attempts. `usage-cache.json` contains readings and rate-limit cooldowns, never tokens.

## Calendar settings

| Key | Type | Default | Meaning |
|---|---|---|---|
| `calendarJoinEnabled` | bool | `true` | Show the Join button in the bar for meetings with a video link, from 5 minutes before the start |
| `calendarEnabled` | bool | `true` | Show upcoming events in the clock flyout; while enabled, opening the flyout can request access. In Calendar settings, use **Allow calendar access** |
| `calendarDays` | integer | `7` | Upcoming rolling range in local calendar days: 1, 3, 7 or 14; other values recover to 7 |
| `calendarExcludedIDs` | array of strings | `[]` | EventKit calendar identifiers to exclude; new calendars are included automatically |

Fields decode independently: malformed calendar settings do not reset other valid settings. The configuration stores only calendar exclusions and display preferences, not events or account credentials. Use Settings → Integrations → Calendar to select accounts’ calendars. Add or sign in to accounts manually in System Settings → Internet Accounts, and enable Calendars for each account.


## Tray widgets and Projects

### Tray item ids

`trayLayout` and `trayOrder` use these ids. Default order is the table's order; the clock, the Join button and the More button (`__t_clock`, `__t_join`, `__t_more`) are fixed and not configurable.

| Id | Item | Default place |
|---|---|---|
| `__t_kb` | Keyboard | More |
| `__t_wifi` | Wi-Fi | Bar |
| `__t_bt` | Bluetooth | More |
| `__t_bright` | Brightness | More |
| `__t_vol` | Volume | Bar |
| `__t_music` | Music | Hidden |
| `__t_usage_combined` | Claude & Codex | Bar |
| `__t_system` | CPU and memory | Bar |
| `__t_disk` | Disk | Bar |
| `__t_weather` | Weather | Hidden |
| `__t_docker` | Docker | Bar |
| `__t_servers` | Local servers | Bar |
| `__t_projects` | Projects | Bar |
| `__t_neon` | Neon (shown only while connected) | Bar |
| `__t_mail` | Mail | Bar |
| `__t_tasks` | Tasks | Bar |
| `__t_batt` | Battery | Bar |
| `__t_user` | User | More |
| `__t_downloads` | Downloads | More |
| `__t_trash` | Trash | More |

For Disk and CPU and memory only, when `trayLayout` has no entry, `diskEnabled: false` / `monitorEnabled: false` still hides the item (settings from before the layout existed).

### Music settings

Settings → Tray → Music. Spotify was retired from the widget: its old keys are no longer read or written, and a saved preference for it means automatic.

| Key | Type | Default | Meaning |
|---|---|---|---|
| `musicYouTubeEnabled` | bool | `true` | Use YouTube Music tabs in Chrome or Brave as a source (the "Browser tab fallback") |
| `musicEmbeddedEnabled` | optional bool | unset | The YouTube Music player inside Cala. Unset: not chosen yet, so the Settings switch shows off and the widget can activate it (that writes `true`); `false` disables it |
| `musicEmbeddedKeepReady` | bool | `true` | With the embedded player on and signed in, load YouTube Music when Cala starts |
| `musicEmbeddedSignedIn` | bool | `false` | Written by Cala: whether the embedded player was last seen signed in. Not a setting to edit |
| `musicFocusPlaylist` | string | `""` | Playlist to play when the YouTube Music queue is empty. Accepted only as an `https` link on `music.youtube.com`, `youtube.com` or `www.youtube.com`, path `/playlist` or `/watch`, with a `list` made of letters, digits, `-` and `_`; it is used as `https://music.youtube.com/playlist?list=…`. Anything else is ignored (Settings asks for a YouTube playlist link) |
| `musicPreferredSource` | string | `""` | `""` (automatic), `youtubeMusicCala` (YouTube Music in Cala) or `youtubeMusic` (Chrome / Brave tab). Any other value becomes `""` |

### Projects settings

Settings → Tray → Projects (connections are under Integrations).

| Key | Type | Default | Meaning |
|---|---|---|---|
| `preferredCodeEditor` | string | `""` | Editor that opens local clones and server folders: `""` (automatic: first installed of the list), or the bundle id of Cursor (`com.todesktop.230313mzl4w4u92`), Visual Studio Code (`com.microsoft.VSCode`), Zed (`dev.zed.Zed`) or Windsurf (`com.exafunction.windsurf`). A value that is not in this list behaves as automatic; if the chosen editor is not installed, nothing opens |
| `projectsNotify` | bool | `true` | Notify when pull request checks, default-branch checks or production deploys fail. Needs the Notifications permission |
| `projectsPinned` | object | `{}` | Lowercased GitHub login → sorted list of pinned item ids. Written by the pin button |
| `projectsSnoozed` | object | `{}` | Lowercased GitHub login → (item id → date it was snoozed until). Written by Snooze and Undo |

Settings → Integrations → Neon connects the account and manages alerts. Settings → Tray controls the Neon icon’s placement through `trayLayout` and `trayOrder`. Hidden pauses readings and alerts.

| Key | Type | Default | Meaning |
|---|---|---|---|
| `neonConnected` | bool | `false` | Read Neon usage using the existing Neon CLI session. Set by Connect after a successful read and cleared by Disconnect |
| `neonNotify` | bool | `true` | Notify when Free plan quota runs low. Needs the Notifications permission |

## `language`

Interface language: `"system"` (default, follows the first preferred language of macOS; Spanish if it is Spanish, English otherwise), `"en"` or `"es"`. Any other value becomes `"system"`. Set in Settings → General → Language. Most texts switch at once; menus and tray names built at launch switch after reopening Cala.

## UserDefaults keys

Small state that is not a setting. `defaults delete local.cala` removes all of it (Uninstall does so too).

| Key | Type | Meaning |
|---|---|---|
| `onboardingCompleted` | bool | The welcome's "What do you want to use?" answer was saved, or the install predates the welcome |
| `onboardingPending` | bool | A first-run welcome was shown and not answered yet; cleared with the answer |
| `loginItemChosen` | bool | Set when the welcome is finished with **Start using Cala**. Until then the welcome's Open-at-login switch starts on |
| `loginItemDesired` | bool | Saved Open-at-login preference. Absent: Cala derives it from the current registration |
| `loginItemRegistrationPath` | string | Path of the copy registered with SMAppService, used to register again after a move |
| `update.state` | data (JSON) | The updater's memory: last attempt, manual attempt and success, failures, retry time, highest build seen, skipped version, blocked builds, downloaded update, install-failed flag, last result. Reset with `defaults delete local.cala update.state` (see [updates.md](updates.md#9-persistence)) |
| `crashLastSeen` | number | Time (seconds since 1970) of the newest crash report already seen. The first run writes the current time so older reports are never offered |
| `restartSnoozeUntil` | number | Time (seconds since 1970) until which the restart recommendation is postponed |
| `calendarJoinDismissed` | array of strings | Occurrence ids (calendar, event and start) whose Join button was used or dismissed; the latest 50 are kept |
| `usageAlertResetDates` | object | Quota alerts already sent: alert id → reset time (seconds since 1970). Entries older than 10 days are dropped when a new one is written. Filled once from the older `usageAlertsFired` |
| `ServersProjectRoots` | array of strings | Parent folders of projects seen behind running local servers, newest first, at most 12. Cala also looks in the usual names under your home folder (`Projects`, `Proyectos`, `Developer`, `Code`, `code`, `dev`, `src`, `repos`, `work`, `GitHub`, `Documents/GitHub`, `Documents/Projects`) |
| `dockerDashboardTipDismissed` | bool | The Docker dashboard tip was dismissed |
| `tasksURLCacheMigrated` | bool | Task responses that older versions left in the URL cache have been removed |
| `deniedAppMenuDataPaths` | array of strings | App-data paths macOS refused to let Cala read for app menus. Only read and written on macOS 27 or later |
| `cleanup.lastCompletedScanSeconds` | number | How long the last completed Free up space scan took, used to estimate progress |
| `projectsTokenIgnored.vercel`, `projectsTokenIgnored.sentry` | array of strings | Keychain entries of older tokens the helper cannot read, set aside per provider |
| `neonAlertRecords` | data (JSON) | Highest Neon alert level recorded per project and metric in its cycle. Includes the initial level and levels recorded while notifications are off. Cleared on disconnect |
| `projectsLegacyTokenRetired.vercel`, `projectsLegacyTokenRetired.sentry` | bool | The token saved by an older version was removed after the new one was stored |
| `mailKeychainMigrated.<account id>` | string | Identity (code hash) of the Keychain helper that stored that Mail account's password; a different value means macOS may ask again |
| `loginFocusDirectSwitchFailed` | bool | Switching users directly failed once; the User tray settings then offer the login-focus helper |

## Other files in the support folder

`~/Library/Application Support/Cala/` (the old `MacTaskbar` path is a symlink to it). Besides `config.json`, `zones.json` and the Claude files described above:

| File | Contents |
|---|---|
| `debug.log`, `debug.log.1` | Log of recent activity; rolls over at about 1 MB |
| `cleanup-history.jsonl`, `cleanup-history.1.jsonl` | What Free up space deleted, kept and why (one previous file is kept) |
| `trashed-worktrees.json` | Agent working copies moved to the Trash from the Free up space window (path, repository, place in the Trash, date), so their git entry shows «En la Papelera» instead of offering to clean it. A record is dropped once git no longer lists that entry |
| `saved-worktrees.json`, `worktree-scan-roots.json` | Recovery index of saved work, and a cache of the folders where agent working copies were found |
| `Worktree Backups/` | Private copies of work saved before Free up space deletes a worktree. Verified ones are removed after 30 days (see [features.md](features.md#free-up-space)); uninstalling keeps them |
| `cleanup-scan/`, `codex-rollout-cwds.json` | Caches that speed up the Free up space scan |
| `Cleanup Searches/` | Saved Finder searches that Free up space opens |
| `startup-last-scan.json` | Counts and date of the last review of programs that start on their own |
| `mail-accounts.json` | Mail accounts (passwords are in the Keychain, not here) |
| `tasks-google.json` | Google Tasks: signed-in email, shown lists and selected list (the token is in the Keychain). See [tasks.md](tasks.md) |
| `usage-cache.json`, `claude-usage.json`, `usage-history.json`, `usage-forecast-v1/`, `usage-codex-reset-attempts.json` | Claude and Codex usage readings, history and forecast data; never tokens |
| `claude-renew.lock`, `claude-renew.lock.deadline` | Keep Claude login renewals to one at a time and spaced out |
| `update-pending.json`, `update-blocked.json`, `update-rollback` | The update being installed (shared with the updater helper), the builds the updater refuses to install again, and the marker of a rollback in progress. See [updates.md](updates.md) |
| `report-log.jsonl` | Versioned log of recent activity (launches and Google Tasks requests) that "Report a problem" shows you before sending |
| `running.lock`, `clean-exit-<pid>`, `no-relaunch`, `relaunch-times`, `watchdog.sh` | Crash relaunch watcher; see `relaunchOnCrash` |
| `relaunch-pending` | Written by `install.sh` so the old copy keeps the Dock hidden while the new one starts |
