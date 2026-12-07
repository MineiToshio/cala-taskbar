# Troubleshooting and known limits

## Quick checks
- Is it running? `pgrep Cala`
- Crash reports: `~/Library/Logs/DiagnosticReports/Cala*.ips` or `Cala*.crash` in the same directory
- Debug log: `~/Library/Application Support/Cala/debug.log` (one rotated backup, `debug.log.1`; window titles are not logged)

## Problems
| Symptom | Cause / fix |
|---|---|
| "Falta el permiso de Accesibilidad" even after granting | Stale grant after a signature change. Run the `tccutil reset` commands in [setup.md](setup.md), relaunch, grant again |
| Previews show an icon instead of a thumbnail | Screen Recording not granted, or the window was minimized before the bar started (no thumbnail was ever taken) |
| App crashes on launch | Check the crash report. If it shows a TCC violation for a missing privacy usage key, check the bundle’s `Info.plist` and `build.sh` |
| Wi-Fi panel has no network names | Location Services not granted |
| No badge on an icon | The Dock must be running (it can be hidden). Badge key is the Dock item title or bundle path |
| Close (X) does nothing in a preview | The window is not visible to Accessibility (ghost). See Notes below |
| Native Dock shows again | Dock settings were reset (e.g. after a macOS update). Toggle Settings → Taskbar → macOS Dock → Hide the macOS Dock off/on, or quit and launch a fresh process. Reopening an already-running instance only shows Settings |
| Show desktop leaves a window | Full-screen windows and windows on other Spaces can reject minimization; failed restores remain pending for another attempt |
| Peek does nothing | The window is minimized, on another Space, or Accessibility is not granted |
| Option+Tab does nothing | Open Settings → Window switcher. Its status shows whether the module is off, needs Accessibility, or is still preparing the shortcut. Screen Recording adds thumbnails |
| Zones does nothing | In Settings → Zones, check module status, the active layout and **Activate zones with**. For trackpad drags, use **Hold Shift** or **Either gesture**. If the overlay still does not appear, check the `zones:` log for an unconfirmed probe, missing permission or a drag without a layout or eligible target |
| I quit the bar by accident | Open "Cala" from Spotlight or Launchpad; reopening a running app opens Settings |
| Previews from another tool still appear | A previously started copy keeps running after deleting the app. Quit it, or log out / reboot (other user sessions need their own logout) |
| macOS says "cala-keychain wants to access key "Cala Mail" in your keychain" | Expected once per mail account saved by an older Cala, after the update that brings the Keychain helper (`Contents/Helpers/cala-keychain`): up to two windows (access list, then the login keychain password). Click Always Allow in both (Enter picks the one-time Allow). The helper then copies the password into its own entry (account `v2:<email>`) and reads only that, so later launches and updates do not ask. It comes back only if a release replaces the helper, or when switching between ad-hoc and Developer ID builds |
| Settings → Vercel or Sentry says "Paste the token again so Cala can read it without asking for your password." | The token was saved by Cala 1.5.31 or earlier, in an entry ("Cala Projects") that macOS opens only after asking for your login keychain password. Paste the token and press **Save and test**: Cala stores it through its Keychain helper (service "Cala Mail", account starting with `projects:vercel` or `projects:sentry`) and no window appears again, also after updates. You can delete the old "Cala Projects" entry in Keychain Access |
| The Keychain windows come back on every launch | The copy into the `v2:` entry failed (`debug.log`: `mail: copying the app password into the helper's item failed`), so Cala keeps reading the old entry. Manual fix: Keychain Access → search "Cala Mail" → open the entry whose account is the plain email → Access Control → + → add `/Applications/Cala.app/Contents/Helpers/cala-keychain` (⌘⇧G) → Save Changes |
| Mail shows a Keychain error and the windows do not appear, for an account that worked before | The helper's own `v2:<email>` entry exists but cannot be read (denied, or damaged). Once an account was moved Cala never falls back to the old entry. Denied: press Refresh and click Always Allow. Otherwise delete the `v2:<email>` entry in Keychain Access and press Refresh: Cala explains, reads the old entry once more and copies it again (if the old entry is gone too, re-enter the app password in Settings → Integrations → Mail). `debug.log`: `mail: … sync failed keychain` / `keychainDenied` |
| Old "Cala Mail" entries left in Keychain Access | Entries whose account is the plain email were made by Cala before the helper; macOS does not let the helper delete them. Once the `v2:<email>` entry exists (or after removing the account in Cala) delete them by hand in Keychain Access |
| Mail: "Restart Cala to refresh its Keychain access." | The helper refused the caller (exit 77): usually Cala.app was replaced while the old copy kept running. Quit and reopen Cala. If it persists, the bundle is inconsistent (e.g. re-signed with another identifier): reinstall. `debug.log` has `mail: Keychain helper … failed (77)` with the reason |
| Mail: "macOS couldn't confirm that the Keychain request came from Cala." | Developer ID builds only (exit 78): the OS did not provide an anti-race check, so the helper fails closed. Restart the Mac; if it keeps happening, reinstall Cala (check `debug.log` for the reason) |
| A deleted or archived message reappears with a notice | The server refused the action or there was no connection (no network, or a link that died); Cala never leaves a move pending, so the row comes back. If the notice says "check the inbox", the connection dropped while the server may have done it: look in Inbox before repeating. `debug.log`: `mail-timing optimistic-revert … reason=…` |
| Mail feels slow or stops updating | `grep mail-timing ~/Library/Application\ Support/Cala/debug.log`: `link-dead`, `connection-lost` and `retry-wait` lines show reconnects; `sync-done … total_ms bytes` shows sync cost. See [mail.md](mail.md#observability) |
| Mail account shows an error | Check that IMAP is on and that you used an app password, not the normal password (Gmail needs 2-Step Verification). Outlook and Hotmail are not supported |
| Two bars overlap or one is missing after plugging a screen | Bars are rebuilt 0.4 s after a screen change. Quit and reopen if it does not settle |

An unreadable or malformed configuration is preserved as `~/Library/Application Support/Cala/config.json.bad` when possible, and the app uses defaults. Mistyped individual fields use their defaults while valid fields are retained; the bar's numeric settings are clamped (the saved original Dock values are never altered). Check `config:` log entries before recovering the backup. If the invalid file cannot be preserved, saving is disabled for that run so the original is not overwritten.

## Known limits
- **Third-party menu bar icons** stay in the macOS menu bar at the top of the screen. In Cala’s bar settings, you can hide the whole menu bar and bring it back by moving the pointer to the top edge.
- **Notes (and similar apps)** keep invisible windows of closed notes. They are filtered out: windows macOS does not report are not listed unless the app is hidden. A real window on another Space that Accessibility does not report will not appear in the preview.
- **Space reservation** is an approximation (it shrinks the active window), only on the primary screen and only with auto-hide off. Windows that reject the requested height are skipped until the app restarts.
- **Notifications** from other apps cannot be read by macOS apps, so the clock panel only links to the notification settings.
- **Peek** raises the real window (it is not a Windows-style overlay) and briefly activates its app. Leaving brings the previous app forward through Accessibility (AXFrontmost) and raises its saved window; apps that ignore those requests may not get focus back exactly.
- **Switching users** uses private login.framework and SkyLight APIs, which may break in a macOS update. On macOS 27, choose the target account on the general login screen.
- **Low Power Mode** needs the administrator password on every change.
- **Brightness** is shown only when `DisplayServices` reports it for the main display.
- Bluetooth, brightness and the "show Dock badges" feature use **private macOS APIs / the Dock's AX tree**; a macOS update can break them.
- Chrome "New window" does not open the profile picker (same behavior as the tool it replaces). The picker can be opened with `open -a "Google Chrome" "chrome://profile-picker"`.
- Tray panels and previews show the hand cursor over their whole area, because non-key panels cannot report which control is under the mouse.

## Fast User Switching
Cala passes a validated OpenDirectory record dictionary (`dsAttrTypeStandard:*` keys with array values, including the target short name in RecordName[0]) to `SACSwitchToUser`. If the function is missing or rejects the request, as it does on macOS 27, Cala tries `SACSwitchToLoginWindow` to show the account list. A return of 0 from either function acknowledges receipt by loginwindow; switching happens asynchronously. Cala polls its original session's `kCGSSessionOnConsoleKey` through SkyLight every 0.25 s for up to about 3 s. Repeated clicks are ignored while the switch is pending. If preparation fails, the available API calls fail, or verification fails, Cala falls back to the lock screen once (Ctrl+Cmd+Q). Success is sticky for each attempt; the main-queue fallback rechecks the attempt and success state. A continuous monotonic clock measures the timeout, including suspension: verification delayed beyond 6 s is logged as unknown, probably switched, and does not lock the screen.

Check `switch user:` entries in `~/Library/Application Support/Cala/debug.log` for the return code, elapsed switch time or fallback reason. To check which user SecurityAgent loaded and focused after an owner-initiated switch:

```sh
log show --predicate 'process == "SecurityAgent"' | grep -E "Loaded user|focusing"
```

An acknowledgement alone does not prove that the selected user's login screen appeared; the console check verifies that the original session left the console, and SecurityAgent's log identifies the selected user.

## AI usage indicator
- **No glyph:** check Settings → Integrations → Claude & Codex, the master/provider toggles and detection status. Install Claude Code (CLI or app) and sign in there (`claude`, then `/login`); for Codex, install the CLI or app and sign in with ChatGPT. The tray stays empty for unavailable providers.
- **`n/a`:** the provider may be offline, timed out, signed in with an unsupported account, or returning a changed private schema. Last good data stays visible when available. Only returned windows appear; no 5-hour row can be normal for a plan.
- **Rate-limited:** wait for the displayed retry countdown. Refresh is disabled throughout cooldown; repeated requests are coalesced. Restarting retains the cooldown. Backoff starts at 60 seconds and grows to 30 minutes.
- **Session expired:** open Claude Code or Codex to refresh its own session. Cala never refreshes or writes tokens. Claude credentials are reread on the next attempt; a 401 gets only one reread/retry.
- **Custom folders:** set the Claude config directory or Codex home in Settings → Integrations → Claude & Codex, or export `CLAUDE_CONFIG_DIR` / `CODEX_HOME` in your login-shell setup. Shell variables are read once per launch. Settings folder overrides update live. Claude's Keychain service includes a directory hash when an explicit directory is used.
- **Old reading:** “Updated … ago” is the source reading age. Revealing the bar or opening the flyout revalidates after 120 seconds for Claude / 60 for Codex. Manual Refresh bypasses age and error-backoff limits with a 15-second floor after failures. A final Claude 401 remains blocked until its credential expiry value or token fingerprint changes. Other failures back off automatically from 120 seconds to 30 minutes. Hidden bars do not poll the APIs. Local Codex log events and optional Claude statusLine events can update readings without network calls.
- **statusLine conflict:** Cala preserves your existing command. Follow the command shown in Settings → Integrations → Claude & Codex, feeding it your script's original stdin JSON. New sessions may be needed after a settings change. The first preserved settings backup is `settings.json.mactaskbar.bak` in your Claude config folder. Existing backups are never overwritten; a backup left by an older app version may already contain that version’s edits. Claude config folders must already exist, and folder fields apply on submit/focus loss. An already-owned statusLine causes no rewrite on launch.

Inspect `~/Library/Application Support/Cala/debug.log` for `usage:` lines: provider, fetch status (0 for transport/process failure), elapsed milliseconds, cooldown seconds and outcome. These lines contain no tokens, emails or account IDs. A valid response with an unknown schema shows `n/a` even if its status is 200. Do not paste credential files into bug reports.

## Calendar events
- **Permission denied / write-only:** open System Settings → Privacy & Security → Calendars (also linked from the flyout) and grant Cala full access. Write-only access cannot read upcoming events. Return to the app or reopen the calendar pane to refresh. A managed/restricted Mac may require an administrator to change the policy; Cala cannot bypass it.
- **An added Google/iCloud/Exchange account or calendar is missing:** enable the **Calendars** toggle for that account in System Settings → Internet Accounts, and verify that its events appear in Apple Calendar. The Calendar settings section’s Add account button opens Internet Accounts directly; sign-in is manual. Allow macOS to finish synchronization, then reopen the pane. Cala only sees calendars available through EventKit on this Mac.
- **A calendar is visible but events are missing:** ensure its checkbox is selected in Settings → Integrations → Calendar and try the 14-day range. Past/ended and canceled events are omitted. Ongoing and all-day events that overlap the range are included. Excluding every calendar intentionally gives “No upcoming events”.
- **No Join button:** it is shown only for HTTP(S) Meet, Zoom/ZoomGov (including their subdomains), Teams (`teams.microsoft.com` / `teams.live.com`) and Webex (`*.webex.com`) meeting links in the event URL, location or notes. Other links and non-web schemes are not opened as meeting links.
- **An event click opens Calendar without selecting it:** specific-event links use an undocumented `ical://ekevent/…` route and may change between macOS releases. The safe fallback opens Calendar.app; navigate to the event’s displayed date. No AppleScript or duplicate event files are created.
- **Privacy / distribution:** every user grants their own calendar permission. `build.sh` supplies `NSCalendarsFullAccessUsageDescription` and the legacy `NSCalendarsUsageDescription`. Use the built, signed app bundle; a raw executable lacks its privacy descriptions. Disabling upcoming events stops reads and clears in-memory snapshots. Cala does not store event content, transmit it, or handle your calendar account passwords.


## "Cala can't be opened" / "Apple could not verify Cala"
If Gatekeeper blocks Cala at first launch, approve it once: macOS 15+ → open Cala, Done, System Settings → Privacy & Security → **Open Anyway**; macOS 14 → right-click → Open; or `xattr -dr com.apple.quarantine /Applications/Cala.app`. See the README.

## Cala froze at first launch (older builds)
Builds before commit 3018657 could hang on a Mac where the Bluetooth permission had not been decided yet. Update to a current build.

## Tray menu highlighting

After closing a menu opened from the bar or More, run this in Terminal. The absolute path selects the macOS log utility in zsh.

```sh
/usr/bin/log show --last 2h --style compact --predicate 'subsystem == "local.cala" AND category == "MenuTracking"'
```

Each opening produces one notice. Compare a slow opening with a smooth one. Cala does not ask macOS to activate it for a menu, so with another app in front `wasActive`, `activeAtOpen` and `activeAtClose` are normally `false`. `sourceWasKey` tells whether the bar or More window was key before the popup. Compare it with `sourceKeyAtReturn` to check whether More still has keyboard focus after cancellation.

Cala compares the current AppKit event timestamp with system uptime. Each latency shows the median and p95 of the first 4,096 samples, followed by the maximum across all samples, in milliseconds. An empty sample reads `none`. [NSEvent timestamp](https://developer.apple.com/documentation/appkit/nsevent/timestamp), [system uptime](https://developer.apple.com/documentation/foundation/processinfo/systemuptime)

- `highlights` counts all native highlight callbacks. `highlightMs` measures the age of the current pointer event when AppKit highlights an item. `otherHighlights` includes keyboard navigation, clearing the selection and callbacks without a usable pointer timestamp. `movesAtHighlight` counts distinct mouse-moved timestamps seen by the delegate.
- `behindMs` estimates how much newer the last hardware movement of the same type was at highlight time. Cala samples in the background up to 20 times per second and discards readings if newer movement or a slow query makes the timestamp ambiguous. `behindSamples` gives the number of usable readings.
- `slowHighlights` counts pointer highlights over 50 ms. Up to four notes give the lag, sampled lead (`unknown` when unavailable), and whether Cala was active and had a key window at the callback.
- `moves` counts distinct movement timestamps seen by the run-loop observers. AppKit can handle several events between observations. `hidMoves` counts movement and drag events seen by the menu’s passive session tap, including while a submenu is open. It reads `unknown` when the tap could not start. `moveHz` uses the observed event timestamps for gaps under 100 ms.
- `deliveryMs` measures the event’s age when the observer first sees it. It includes time spent handling the event before that observation.
- `roleAtOpen` gives the kernel scheduling role and `nappedAtOpen` reports process suppression when AppKit opens the menu. [XNU process flags](https://github.com/apple-oss-distributions/xnu/blob/main/bsd/sys/proc_info_private.h)

`durationMs` includes time spent choosing. `longestMs`, `over16` and `over50` measure awake time per observed main-loop iteration, excluding waits for input. A zero `turns` count means no iterations were observed in the monitored modes. `longestSources` and `slowSources` count instrumented callbacks in the longest iteration and across iterations over 16 ms. A callback in the same iteration is a lead for investigation. A deferred rebuild or skipped poll records only the decision to postpone the work. Uninstrumented framework and app work can also contribute.
