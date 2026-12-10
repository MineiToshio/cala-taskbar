# Features

## Modules
Cala is a set of four modules. Each one starts and stops on its own, live, from Settings → General → **What Cala does**; a stopped module holds no event taps, timers, observers or windows.

| Module | What it is | Permissions |
|---|---|---|
| **Bar** | The taskbar at the bottom of every screen (everything under "Bar basics" onwards) | Accessibility, Screen Recording |
| **Tray** | The right side of the bar: Wi-Fi, sound, battery, disk, optional weather, calendar, usage, mail. Runs with the Taskbar. Its switch stays editable while the Taskbar is off. | Optional ones asked when used |
| **Switcher** | Option+Tab (optionally Cmd+Tab) window switcher | Accessibility, Screen Recording |
| **Zones** | Drag a window and drop it into a zone of a layout. See [zones.md](zones.md) | Accessibility only |

- **First run.** The welcome asks "What do you want to use?" (Bar, Zones, or both; at least one). Choosing Bar turns on the Bar, its tray and the switcher. Both boxes start unchecked. Your choice starts the modules and determines which permissions the welcome asks for. At launch, Cala sets up the updater, checks for crashes and starts the crash watchdog if enabled. Mail, Claude & Codex, Tasks and Projects wait for the welcome to finish. Quitting before answering shows the welcome again.
- **Upgrading.** Existing users keep exactly what they had: Bar, Tray and Switcher on (a switcher you had turned off stays off), Zones off, no welcome. No setting was renamed.
- **Bar off.** No bar is created and no space is reserved; the macOS Dock and menu bar are left alone (and put back if a crash left them hidden). Cala lives in the menu bar: a status icon with **Settings…**, **Zones editor…**, one layout menu per monitor, **Report a Problem…** and **Quit Cala**. With the Bar on, the icon appears when Zones is on and **Show the icon in the menu bar** is enabled in Settings → Zones. Someone who only wants zones turns the Bar off and has nothing else on screen.
- **Settings keeps all pages visible.** Use General for the module summary or open any module directly. Settings remain available while the module is off.
- The debug log starts each launch with `modules: active=… off=… source=…`, and each live change logs `module <name>: started` or `stopped`.

## Zones
Drag a normal window, including Cala’s Settings, by its title bar, **right-click or hold Shift** to show the zones of that monitor, and release over one: the window takes its position and size (with a configurable gap). Hold **⌘** to cover several adjacent zones; drag a snapped window out and it gets its old size back. The full-screen editor offers eight templates and custom layouts in Tiles or Free mode. Free layouts can overlap, with the smallest zone winning. Each display has its own layout or can be set to Off. A tab pulled out of Chrome, Brave or any similar tabbed app can also snap once Cala identifies a single new window following the pointer. Zones needs only Accessibility. Everything is described in [zones.md](zones.md), including the gesture prototype (the right-click mid-drag was verified live by the owner) and a manual test checklist. While zones show, a **Change layout** pill at the top of the screen opens into that monitor's layouts; rest on one to switch.

## Bar basics
- One bar per screen, at the bottom, above normal windows (status-bar level), on every Space.
- **Icons only.** The app name and window previews show on hover.
- **Auto-hide** (default): the bar slides away. To bring it back, rest the pointer at the bottom edge or push it deliberately against an edge where the pointer stops. A quick pass or click at the edge won’t reveal it. Release any mouse buttons before trying again. Can be turned off.
- **Icon alignment per screen:** left or center, set in Settings → Taskbar → Displays (typical use: left on the laptop, center on an ultrawide).
- **Indicators under each icon:** accent-colored wide bar = app has focus; small gray bar = running with windows; small gray **dot** = running but with no windows (so you still notice apps using memory); nothing = not running.
- **Reopening the app** (Spotlight, Launchpad, Finder) while it runs opens the Settings window.

## Pinned apps and running apps
- Pinned apps come first, then other running apps by launch time, unless you reordered them.
- **Drag to reorder:** press and drag any icon. It lifts (slightly larger, with a shadow) and follows the mouse while the others slide aside; on release it settles into place. The order is saved in `config.json` (`order`). Dragging works inside one bar, not across screens.
- Click: opens the app if closed; if running, behaves like Windows (activate; minimize if it is the only visible window of the active app). The click fires on mouse-up so it can be told apart from a drag.
- **Middle click** on an icon: opens a new window of that app (or launches it).
- Shift+click on a running app also opens a new window (Cmd+N).
- Pin and unpin from the icon's context menu.

## Window previews
- Hover over an icon (50 ms by default, adjustable) to see up to six window cards: app icon, title, close button and a live thumbnail.
- **Live view:** while the preview is open, visible windows refresh about 8–10 times per second (even if other windows cover them, e.g. a YouTube video keeps playing in the card). It stops the moment the preview closes.
- **Minimized windows** cannot be drawn by macOS, so they retain a recent cached thumbnail when available. The bar captures before its own minimize actions and when the yellow button is pressed. With the switcher enabled the bar also handles Cmd+M: it snapshots the focused window, then minimizes it. If the window cannot be minimized (no enabled minimize button, fullscreen, no answer from the app) the original Cmd+M is handed back to the app, never in addition to the bar's own minimize. Windows minimized before the bar started may show only an icon. The cache keeps at most 100 thumbnails.
- **Peek:** hovering a card brings that real window to the front for a moment (after ~40 ms); leaving restores the previous app and window. Clicking the card keeps the window. Not applied to minimized windows or windows on other Spaces (that would switch Space).
- Click a card to raise that window; click the X (or **middle-click** the card) to close it.
- Previews can be resized in Settings → Taskbar → Taskbar style and previews.

## Context menu on an icon (opens above the bar)
- **Dynamic "New…" items** read from the app's own File menu (items starting with "New"/"Nuev", up to 4). No per-app hardcoding.
- Open (if not running), Pin/Unpin and Show in Finder. Other running apps offer **Cerrar todas las ventanas**. Regular apps other than Finder and Dock also offer **Salir de…**, which requests a normal quit without a Cala confirmation.
- Cala's own icon offers **Cerrar ventanas** when it has windows open. It closes those windows, including minimized ones, and Cala keeps running.

## Quick menu (right-click empty bar space)
Hide automatically, Theme, Transparency, **Settings…** and **Report a Problem…**. There is deliberately no Quit here, so nobody exits by accident.

## Settings window
The resizable Settings window has eight rows in one sidebar, in the order below. A module’s page always shows its saved settings and status, with an **Enable** action when off. If the Taskbar is off, the Tray can enable both modules together.
- **General:** **What Cala does** gives each module a switch, status and direct link. Language, open at login and the shared **Cala theme** are here.
- **Zones:** **Edit zones…** opens the editor. Below it are the layout for each display, snapping gesture, gap, layout strip and help for macOS edge tiling.
- **Taskbar:** auto-hide, the macOS Dock and menu bar, a live bar demo with icon size and transparency, preview delay and width, and alignment per display. **Reset taskbar appearance…** confirms before resetting the shared theme and the four visual settings.
- **Window switcher:** **Option + Tab** readiness based on the shortcut’s event tap and permissions. The status distinguishes waiting for Accessibility, retrying the shortcut, and ready with or without thumbnails. This page also has **Also use Command + Tab** and instructions for search and window actions.
- **Tray:** item placement and order. Rows with chevrons open item details, including Projects, CPU and memory, Disk, Weather, Mail, Tasks and Claude & Codex. Click a row outside its handle, then use its back row to return. Using the Tray requires the Taskbar.
- **Integrations:** **Mail**, **Tasks**, **Calendar** and **Claude & Codex** open in the right column. The back button returns to the list used to open the detail.
- **Permissions:** access status and the module or feature that uses each grant.
- **Help and diagnostics:** version, releases, feedback and welcome replay. **Advanced options** contains recovery, diagnostic files, Quit and Uninstall.

## Themes and transparency
Nine themes: System (translucent material), Graphite, Midnight, Ocean, Sunset, Forest, Lavender, Candy, Snow. Each sets the background (solid or gradient), the accent color (start button, active indicator, selection marks, today in the calendar, switches and sliders) and forces light or dark text so everything stays readable. Transparency (0–80 %) only affects the bar background, never icons or text. Tray panels and previews use the same theme (their opacity never drops below 80 % for legibility).

## Window switcher (Option+Tab)
Like Cmd+Tab, but **per window instead of per app**: two windows of the same editor appear as two cards.
- Hold **Option** and press **Tab**: a panel with one thumbnail card per window (app icon + title), most recently used first, minimized windows included. The first Tab selects the previous window.
- Tab / right / down = next; Shift+Tab / left / up = previous; click a card to pick it; Esc cancels; releasing Option opens the selected window. These keys belong to the switcher only while Option is held: plain Tab and anything typed after releasing Option go to the app, even if the window list is still loading.
- While the switcher is open: **W** closes the selected window, **Q** quits its app, **M** minimizes or restores it (the card stays in the list). **Type** any letters to filter by window title or app name (Backspace edits, Esc clears the search first, then cancels); once a search has started W/Q/M are just letters, and `/` starts a search explicitly so you can look for a name that begins with w, q or m.
- Optional **Cmd+Tab replacement** (Settings → Window switcher): the app intercepts Cmd+Tab before macOS and shows this switcher instead.
- Uses the active theme. Needs Accessibility. Up to 20 windows: current-Space windows in front-to-back order first, followed by other windows reported by Accessibility, including minimized windows and windows on other Spaces. Picking one on another Space can switch Spaces.

## Notification badges
Red badges on icons using the numbers shown by the Dock. Numeric labels show the count; non-numeric labels show a dot. Requires the Dock process to keep running (it can be hidden).

## Hiding the macOS Dock
Settings → Taskbar → "Hide the macOS Dock" turns on Dock auto-hide with a 1000 s delay and restarts the Dock (no Terminal). Turning it off restores the exact previous values (saved in `config.json`). If the Dock was already hidden by hand, the app adopts that state at launch. "Restore the Dock when quitting Cala" (default on) gives the Dock back on quit and hides it again on the next launch.

## Show desktop
A thin strip at the far right edge.
- Tries to **minimize all non-minimized AX windows** of regular, non-hidden apps.
- If nothing can be minimized: **restores** all windows still pending from earlier show-desktop clicks and brings forward the app that was originally in front.
Full-screen windows and windows on other Spaces may reject minimization. Clicks are ignored while a show-desktop action is in progress; failed restores remain pending.

## System tray (all screens)
The clock and show-desktop strip have fixed positions. The tray’s other items follow the saved placements and order described in [Tray layout](#tray-layout-and-the--panel). All flyouts share one opaque, theme-tinted surface with an 18 pt content inset for readability over busy wallpapers. Left-click a tray icon to open its panel above the bar (clicking again or clicking elsewhere closes it):

| Icon | Panel |
|---|---|
| Keyboard language (two-letter code) | List of keyboard layouts, click to switch |
| Wi-Fi (real signal strength) | On/off switch, current network, nearby known networks, other networks (lock = password), Wi-Fi settings |
| Bluetooth | On/off switch, paired devices (click to connect/disconnect) |
| Brightness (only if macOS exposes it) | Slider |
| Sound | Mute switch, volume slider; mouse wheel over the icon changes volume |
| AI usage (Claude + Codex) | One shared control for both providers; remaining quota, reset times, plan badges, update age and refresh |
| Docker (whale with the running container count, when detected) | Manage local containers, images and volumes, and see engine status and disk usage |
| Projects (code icon with a count when there are pending items) | Review requests, your open PRs, default-branch checks, Vercel deployments and Sentry issues |
| Mail (envelope with the unread count) | Latest inbox emails with filter chips for two or more accounts; open one to read it inside Cala, then Archive, Delete or open it in the provider's web inbox (see Mail below) |
| Profiles | Photo and name of each user (photo shown in the tray). Clicking another user opens the login screen with that user preselected, including users without an open session; "login window" locks the screen |
| Battery (same monochrome style as the other icons, percentage underneath; battery-with-bolt symbol whenever it is plugged in) | Power source (adapter or battery), percentage, time remaining, Low Power Mode switch (runs `pmset` through an administrator-password prompt on every change), battery settings |
| Clock | Large time with seconds, full date, month calendar (navigate months, back to today), upcoming events from selected calendars, open Calendar, notification settings |

Fast User Switching sends a validated OpenDirectory record dictionary to `SACSwitchToUser` in PRIVATE login.framework. The request is asynchronous: Cala checks its own session through PRIVATE SkyLight every 0.25 s for about 3 s and falls back to locking the screen if preparation, the request or verification fails. Repeated clicks during a switch are ignored. Success is sticky for each attempt; the main-queue fallback rechecks the attempt and success state. A continuous monotonic clock measures the timeout, including suspension: verification delayed beyond 6 s is logged as unknown, probably switched, and does not lock the screen. These PRIVATE APIs may break in any macOS update; `SLSSessionSwitch*` is blocked for non-Apple callers and is not used.

macOS does not let apps read other apps' notifications, so the clock panel only links to the notification settings.

The pointer turns into a hand over everything clickable.

## Multi-screen
Bars are rebuilt automatically when screens are connected or disconnected. Hover, previews, menus and panels follow the screen under the mouse.

## AI plan usage indicator
- Settings → Integrations → Claude & Codex enables the indicator (on by default) and each provider separately. Detected, signed-in Claude/Codex providers share one control. Set its location and order in **Settings → Tray**.
- Both compact vector marks and readings share one hover highlight and one click target. Each reading shows the percentage remaining in the first available window in this fixed order: 5-hour session → weekly all-models → model-scoped weeklies → other windows by duration ascending. Below 25% is a warning; below 10% is critical. Click the combined control for both providers' available windows: remaining percentages in primary text (amber below 25%, red below 10%), severity-colored remaining-allowance bars, local reset dates and relative times, human-readable plan badges, and a live-updating reading age. Every provider uses this same row order in the flyout, so the tray always matches its first row, regardless of which window has the lowest percentage left. Coral Claude and blue/lilac Codex headings distinguish the provider cards.
- Only windows returned by the provider appear; plans without a 5-hour limit have no 5-hour row. Unknown response schemas show `n/a`. At a passed reset, the old window displays zero used and “Resetting…” until revalidated.
- Refresh bypasses the normal minimum interval, coalesces concurrent requests, and stays disabled during a rate-limit cooldown. Last readings remain visible during refresh and survive app restarts.
- Codex session logs provide local updates automatically. Claude Code statusLine updates are optional and off by default. Enabling sets up a macOS-native script. If another statusLine is already configured, Cala keeps it and shows integration instructions in Settings. See [configuration.md](configuration.md#claude--codex-settings) for the backup and edit rules.

## Upcoming calendar events
- The clock flyout keeps its month view and adds **Upcoming**: ongoing events and events starting within the next 7 days. Settings → Integrations → Calendar changes the range to 1, 3, 7 or 14 days and selects calendars, grouped by macOS account/source. **Configure Calendar…** in the clock flyout opens this detail directly.
- Google personal/work, iCloud, Exchange and other calendars work through macOS Internet Accounts and EventKit. Add accounts with **Add account… (Google, iCloud, Exchange)**, then enable Calendars there; Cala never automates sign-in.
- The feature defaults on. The clock flyout can request full access on first use. In Calendar settings, click **Allow calendar access** to request it. Once access has been granted, the bar keeps events fresh in the background (every 60 s) for the Join button; that never shows a permission prompt. Denied/restricted access displays an inline message and a Privacy Settings button.
- Events are grouped by Today, Tomorrow and weekday/date. Rows show the calendar color, title, time range or All day, and a short location. Current timed events are marked **Now** and the next timed event **Next**. A bounded scrolling list keeps the month visible (at most about eight rows, fewer on smaller screens).
- **Join** opens Meet, Zoom/ZoomGov, Teams (including personal Teams) or Webex links found in the event URL, location or notes. Clicking the event tries Calendar’s event URL, with a plain Calendar.app fallback; selecting the exact event is best effort because this URL is undocumented. No AppleScript or event export is used.
- Events refresh on EventKit changes, app activation, when opening the pane and every minute while the list is visible. Disabled or excluded calendars are not queried. Newly added calendars are included by default. No calendar indicator or notifications are added to the tray.
- Cala only reads calendars, keeps event snapshots in memory, and neither logs nor caches event content. Internet Accounts handles account credentials and synchronization; macOS’s full-access permission is required to read events, though this feature never writes them.

The calendar flyout and permission messages follow Settings → General → Language. With System selected, Cala uses Spanish when the first preferred language is Spanish, and English otherwise. Dates and times use the current locale.

## Weather

Weather starts hidden. In **Settings → Tray**, move **Weather** to the bar or More. By default, Cala checks your Mac’s approximate location about every 45 minutes while the widget is visible and when the Mac wakes. Weather settings and the panel show the city or the rounded coordinates when the city is unknown. Use **Choose a city** in Weather settings to search by name. If a location check fails, Cala keeps using the last location it found and retries after 5, 10, 20, then 45 minutes while the widget is visible. If Cala has no permission or has yet to find your location, Weather uses your saved city when available. The location message includes a shortcut to Location Services.

The tray shows current conditions with a colored icon and the current temperature. Click it to see what it feels like, today’s high and low, and the forecast for the next six hours and seven days, including the chance of precipitation. The panel also shows the current UV index, humidity, wind, and cloud cover. Forecast times and days use the city’s time zone. In Weather settings, you can switch between Celsius with km/h and Fahrenheit with mph and find the links for Open-Meteo and its data license. Apple identifies the city from rounded coordinates, and manual city search uses GeoNames. Cala checks for new readings every 45 minutes when the widget is visible. If a forecast request fails, the panel keeps the latest reading and shows when it was taken.

## Disk space
A drive icon with the **free percentage** sits next to the battery (orange under 20%, red under 10%). Click it for the storage panel: available space (including purgeable, like System Settings), a used / purgeable / free bar and a list of where the space goes: Applications, Xcode and simulators, caches, app data, Claude Code (`~/.claude`), Codex (`~/.codex`), npm / cargo / gradle / bun caches and Homebrew, plus any extra folders you add in Settings → Tray → Disk (for example where your projects or git worktrees live). Click a row to open that folder in Finder. Sizes are measured in the background when the panel opens (at most once every 10 minutes, or "Volver a medir"). It also lists `/Users/Shared` and other macOS user accounts (e.g. a work session), shown as "≥" when their permissions hide some files. "Tu carpeta personal (resto)" covers Documents, Downloads, Desktop and the rest of your home (macOS asks permission once per protected folder), and a last row, "Sistema y otros (no medido)", is the used space minus everything measured (macOS itself, system data, the Trash), so the rows add up to the used total.

## Join button
When a calendar event has a Meet, Zoom, Teams or Webex link (in its URL, location or notes), a **Join** pill appears in the bar from 5 minutes before it starts until it ends, showing the title and "in N min" / "now". Click it to open the link; once you join from the pill it disappears for that meeting. Right-click it for **Hide for this meeting** (or **Calendar settings…**); the next occurrence of a recurring meeting shows it again. The text switches between white and dark to keep its contrast on every theme accent. If two meetings overlap, the one starting closest to now wins. Turn it off in Settings → Integrations → Calendar → Join button. It needs calendar access to have been granted already (open the clock once).

## Quota pace and alerts
Under each active Claude or Codex quota bar, Cala shows when the window resets and what may happen before then. When the estimate suggests quota will remain, the card shows the projected balance. When use could reach the limit and the data supports a time, it shows a local time or range and how long before reset that would be. The card follows your 12- or 24-hour clock setting. A crossing close to reset is shown in quiet text. Strong learned warnings can show an orange symbol. **Quota used up** marks an observed limit in red.

**Still learning · N of 14 days with data** counts distinct local days with live readings for that meter. Imported history and gaps do not count. At 14 days the note changes to **Refining the estimate · 14+ days with data**. A quick estimate blends a typical daily pattern with the hours when you have used that quota. An early range compares usage scenarios. Learned estimates use comparable past usage. Cala updates the forecast when a new reading arrives and uses the latest reading if several arrive during a calculation. While it updates, the previous time can stay visible for the same quota cycle if the balance and related limits are unchanged and the predicted time or range has yet to begin. The previous balance estimate can also stay visible.

Quota alerts are under Settings → Integrations → Claude & Codex. The observed-balance alert fires when a window reaches your threshold (10, 15, 20 or 30%, default 20%). Above that threshold, a strong learned prediction can send an alert when its estimated crossing is within the next hour and before reset, including when the card shows a range. Early estimates and the quiet near-reset note stay in the card. Each type of alert fires once per window cycle. Use **Allow…** next to Notifications to grant access.

## Free up space
The storage panel has **Revisar y limpiar espacio…**, which only opens a window with two lists (opening it deletes nothing; the window says so). Nothing is selected by default. Freeing space asks first in a dialog titled «¿Liberar ≈ X?» that lists every item by group with its size; «Cancelar» is the default button.

- **Copias de trabajo de agentes.** Claude Code, Codex and other agents make a copy of the project (a git worktree) to work in parallel. Cala finds the linked worktrees of every project Claude Code or Codex has opened (exact paths are read from `~/.claude.json` and `~/.codex/config.toml`; nothing else is read from them) plus the extra folders configured in Settings → Tray → Disk. Each repository is scanned in the background (four at a time); a repository git cannot read shows as its own row with the reason, and the rest still show. Each row is a top-level copy with its inner copies, and shows repository, branch, age of the last commit and a state:
  - «Se puede borrar · su trabajo ya está en main», «Se puede borrar · no tiene cambios (la rama se conserva)» and «Se puede borrar · solo tiene archivos que se regeneran» (only the per-lane config `.claude/launch.json` or `e2e/server-env.json` with a changed port, copies identical to a commit, or generated folders like `node_modules`, `.next` or `__pycache__`; `build`, `.cache` and `.wrangler` are never generated, because they can hold signed apps, downloads or a local database).
  - «Tiene trabajo sin guardar: N archivos» (unique files or commits on no branch). A `node_modules` with a file in a package folder newer than its install marker (`.modules.yaml`, `.package-lock.json`, `.yarn-state.yml` or `.yarn-integrity`) counts as a hand edit, so as unsaved work.
  - «En uso ahora · no se toca» (a running process has its working directory or an open file inside; if Cala cannot read the process list with `lsof`, every copy counts as in use), «Protegida · no se toca» with the lock reason (`git worktree lock`), «Tiene otro proyecto dentro · no se toca» and «No se pudo revisar · no se toca» with the reason. Git checkouts anywhere inside dependency folders (`node_modules` with its nested `node_modules`, scoped packages, pnpm's `.pnpm` store and caches such as `.cache/gh-pages`, `.venv/src`, Xcode and SwiftPM checkouts, Terraform modules) are inspected without following symlinks: one with uncommitted changes, a hand-made ignored file such as `.env` (tool output such as `dist/`, `build/`, `*.egg-info`, `__pycache__`, `*.pyc`, `.eslintcache` or `*.log` does not count), or commits on its HEAD, branches, tags, stash or reflogs that no remote has counts as another project inside. A folder there that cannot be read is an error, and so is a tree deeper than 12 nested `node_modules` (or 64 folder levels).

  A copy where someone worked in the last 24 hours (newest of its last commit, its index and its HEAD reflog) shows «Activa hace 20 min»; the bulk buttons skip it, but it can still be chosen by hand.

  Each row has a **Qué hacer** menu, with the estimated size each choice frees:
  - «Nada».
  - «Vaciar dependencias y cachés (≈ X)»: empties `node_modules` (with `package.json`, a lockfile and the install marker), `.next`, `.nuxt`, `.output`, `.svelte-kit`, `.angular`, `.turbo`, `.parcel-cache` and `.vercel/output` (with the tool's config), Swift `.build` (with `Package.swift` and `CACHEDIR.TAG`), Rust `target` (with `Cargo.toml` and `CACHEDIR.TAG`) and Python `__pycache__`, `.pytest_cache`, `.mypy_cache`, `.ruff_cache`, `.tox` and `.nox`. Each folder must be one git reports as ignored, next to a tracked marker, a real folder (not a symlink) and free of inner copies and git checkouts. `.venv`, `build`, `dist`, `out`, `.cache`, `.wrangler`, `vendor`, `Pods`, Gradle and Maven are never emptied. The code and its changes are not touched, and nothing is reinstalled: dependencies come back the next time you or the agent run the project. Shown only when it frees at least 50 MB, for copies that can be deleted or have unsaved work.
  - «Borrar copia (≈ Y)» for copies that can be deleted: inner copies go first with `git worktree remove`, after scanning the group again. Branches are never deleted.
  - «Mover copia a la Papelera (≈ Y)» for a copy with unsaved work, which is never deleted: its dependency and cache folders are emptied first, then the folder goes to the Trash. Git keeps its registration, so the entry shows «En la Papelera» under the list of copies whose folder is gone until it leaves the Trash. Cala remembers it in `~/Library/Application Support/Cala/trashed-worktrees.json`.

  **Marcar las que se pueden borrar** chooses «Borrar copia» for every copy that can be deleted; **Marcar también dependencias y cachés** chooses «Vaciar dependencias y cachés» for the rest that allow it. The arrow expands a row: every change with its class (per-lane config, identical to a ref, regenerates, unsaved, with the unsaved total of files and +/− lines), the dependency and cache folders, the branch and whether it is in main and on the remote, commits on no branch, and each inner copy as a sub-row with its own state.

  Emptying checks the copy again right before acting, moves each folder into a staging folder inside the copy's git folder on the same disk in one step, and deletes it there without following symlinks; if the move fails, the install marker is deleted first and the folder is deleted in place. Leftovers of an interrupted emptying are deleted before the next scan.

  Sizes are estimates («≈», in base-10 units): the selection is measured as one set of folders, so nothing is counted twice, and dependencies shared with other projects are not counted. A copy in the Trash keeps taking space until you empty the Trash. After freeing, the window says «Listo: liberados X. N copias están en la Papelera.»
- **Copias cuya carpeta ya no existe.** Worktrees git still lists but whose folder is gone appear with their path and git's reason. **Limpiar** removes only git's note for that entry, after checking it again (never a global `git worktree prune`); commits on no branch are first saved in a `refs/cala-backups/…` ref. Entries on a disk that is not connected show "Volumen no montado" and cannot be cleaned; a copy Cala moved to the Trash shows «En la Papelera» and cannot be cleaned while it is there.
- **Caches that regenerate.** App caches, one row per installed browser (Chrome, Brave, Edge, Arc, Vivaldi, Opera, Chromium, Firefox, and Safari when macOS lets Cala read it), Xcode DerivedData and device support, npm, `~/.cache`, Gradle, Bun and Cargo caches. Deleting empties the folder's contents, never the folder.
- **Browser rows** cover only downloaded page data: the browser's folder in `~/Library/Caches` plus, in every Chromium profile, Cache, Code Cache, GPUCache, Dawn caches and the Service Worker CacheStorage and ScriptCache, and the shader and component caches. Cookies, saved passwords, history, sessions, Local Storage and IndexedDB are never touched. A browser that is open cannot be ticked ("Cierra Chrome para limpiar su caché") and is re-checked at deletion time. App caches no longer count or delete those browser folders.

After a run the window shows how much space was actually freed.

## System monitor
Click the CPU gauge in the tray to open **Sistema**. Three meters show processor load across all cores, memory used out of installed RAM, and energy impact with the Mac’s thermal status. Each has a short history graph and a status label. The footer opens **Monitor de Actividad** or **Detalles**, which has three sections: **Procesador** (apps and tasks, macOS and core count), **Memoria** (usage, pressure and swap) and **Actividad del Mac** (uptime and counts for unmeasured processes and other accounts). **Monitor de Actividad** is also available at the foot of Details.

The tray and the panel share processor and memory samples, so their meters normally appear immediately. A meter shows a loading placeholder only before its first sample. The Processor and Energy lists show placeholders when there is no usable process reading. Placeholders stay still when Reduce Motion is enabled.

**Lo que más usa** switches between Processor, Memory and Energy and shows up to six rows with proportional bars, including **Sistema y otros** when shown. Shorter screens and notices can leave room for fewer rows. App helpers count toward their app. Expand a standalone tool row to see its processes grouped by launcher app, with **Ir a…** to bring a known launcher forward. When present, **Sistema y otros** follows the last attributed row and also expands.

For Processor and Memory, Cala runs `/bin/ps` while **Sistema y otros** is expanded and the selected list has a fresh reading. The detail uses friendly names for macOS services, groups identifiable helpers under their app, and combines processes from other accounts under **Otra cuenta del Mac** without showing names. **Otros** collects the remaining share. **Reparto aproximado** appears when the probe supplies system-process readings for the selected metric. Otherwise the note reads **Solo mediciones disponibles**.

- **Processor.** On reopening, Cala immediately shows the last validated list when it is at most 30 seconds old, marked **Lectura anterior** while it refreshes. The large CPU number uses that same window so the rows, including **Sistema y otros**, add up to it. The graph continues to show the global sample history. **Cerrar** and **Ir a…** require a validated reading from the current opening that is less than four seconds old.
- **Memory.** Each process scan provides memory footprints in one pass. Cala can show the last list for up to 30 seconds while it refreshes. If none is available, the list shows a short status until the first reading. Cala scales overlapping footprints proportionally if their sum exceeds used memory. **Sistema y otros** shows any positive remainder.

## Mail
Providers: Gmail (and Google Workspace when the admin allows IMAP and app passwords), iCloud and Yahoo. Outlook and Hotmail are not supported (Microsoft requires OAuth). Accounts are added in Settings → Integrations → Mail with an app password; the password is stored in the macOS Keychain (service "Cala Mail") and the account list in `mail-accounts.json`.
- **Inbox:** the tray envelope shows the combined unread count. The panel lists the latest messages (unread rows on an accent card, sender avatar with stable colors) with account filter chips. Loading shows a skeleton; "empty" is only shown after every account has synced once.
- **Reading:** opening a message renders its real HTML in a web view with JavaScript disabled; links open in the browser. Opening shows it as read at once and marks it read on the server right after the body arrives. Recent messages are downloaded ahead of time (the top rows, small ones, not on Low Data Mode or an expensive connection) and kept in a private cache under `~/Library/Caches/<bundle id>/Mail`, so they open instantly, also after a restart. Messages over 25 MB that cannot be read in parts are not downloaded and link to the web inbox.
- **Actions:** Archive, Delete, Mark as read, Mark as unread, Open in Gmail / iCloud Mail / Yahoo Mail. The list changes at the tap and the server confirms in the background; if it refuses or there is no connection, the row comes back with a notice. Click the sender avatar to select several rows and act on all of them at once.
- **Attachments:** a message lists its attachments; click one to download it (nothing is downloaded before), then Quick Look it (except web pages, SVG, XML and messages) or Save to Downloads. Saved files are quarantined like a browser download and never opened by Cala. The limit is 50 MB.
- **Older mail:** scroll to the end of the list to load 25 older messages at a time, up to 500 per account; beyond that the list points to the browser.
- **Sync:** one persistent IMAP connection per account; it uses IDLE for real-time arrivals when the server supports it, otherwise it polls, re-arms IDLE every 9 minutes and notices a silently dead connection within seconds. Syncs download only what is new. Details for maintainers: [mail.md](mail.md).
- **Images:** remote images load by default; Settings → Integrations → Mail turns it off (`mailLoadsRemoteImages`).
- **Keychain prompt:** for an account saved by an earlier Cala, macOS shows up to two windows (access list, then the Mac password) the first time the bundled helper `cala-keychain` reads it; the helper then copies the password into its own entry (account `v2:<email>`) and reads only that, so later launches and updates do not ask. Accounts added later go straight to the `v2:` entry. When Cala can tell from the old entry's access list that macOS will ask, a small notice window explains it first (one or two windows per account) and mail sync waits for "Got it"; when it predicts no window, or cannot tell, the notice only appears if a read is still waiting after a second (a macOS window is up) and closes by itself. The old entry is never deleted (macOS refuses); see [troubleshooting.md](troubleshooting.md) to remove it or add the helper to its Access Control by hand. If the helper refuses the caller, the account shows "Restart Cala to refresh its Keychain access." (or, Developer ID builds only, "macOS couldn't confirm…"); see [troubleshooting.md](troubleshooting.md).
- **Tray panels and the auto-hide bar:** a panel opened with a left click stays open until a click outside, Esc or the same tray icon again; the pointer leaving never closes it, and the bar that owns an open panel stays visible (`PanelPolicy`).

## Tasks

Google Tasks in the tray. Connect in Settings → Integrations → Tasks: the browser opens to sign in with Google, and Cala keeps the sign-in in the Keychain. Then pick the lists Cala shows (each list is a topic, such as Personal or Work) or create one. Lists you leave off stay in Google Tasks.
- **Tray:** a checklist icon with the number of pending tasks due today or overdue. It shows "!" when Google ended the sign-in.
- **Panel:** the header holds the list name (its menu switches between the lists turned on, creates a list or opens the settings to show or hide lists), the "N today" count, + (⌘N) to add a task, refresh and settings. Rows show only the title, a small icon when the task has details, and a due chip on the right (Today in blue, overdue in red, otherwise "Mon 30"). Subtasks are indented. The list scrolls after about eight tasks. Below: a Completed section (last two weeks) and Open Google Tasks.
- **Adding:** + opens a new task at the top with a title, Date, Details, Cancel and Add. Return in the title adds it and leaves the field ready for the next one; Esc closes it.
- **Dates:** Date opens a small floating picker: Today and Tomorrow pills, Remove when the task has a date, and Cala's own month calendar (today ringed, the chosen day filled).
- **Actions:** click the circle to complete or reopen; completing a task completes its subtasks too, as Google's apps do. Click a task to open it in place: title, details (Return starts a new line), Date, + Subtask, a ⋯ menu (open in Google Tasks, delete) and Done. It saves on Return in the title, Done, another task or closing the panel; Esc discards.
- **Subtasks:** folded by default, as an accordion: only one task shows its subtasks at a time. The count with a chevron next to a task unfolds it; opening a task or adding a subtask unfolds that task and folds the previous one. + Subtask adds at the end of the task, in the order written, and the list scrolls to the new field.
- **Right-click** a pending task: Add Subtask, Date (Today, Tomorrow, Choose Date…, Remove Date), Edit, Open in Google Tasks, Delete Task.
- **Reorder:** drag a task among tasks, or a subtask among the subtasks of the same task. A line shows where it lands, and the order syncs with Google Tasks.
- **Completed:** the last two weeks, with completed subtasks under their task. A completed subtask whose task is still pending shows that task's name.
- **Sync:** every 10 minutes, on wake and when the panel opens. Everything syncs with Google Tasks on Android, iPhone, Gmail and Google Calendar. Details for maintainers: [tasks.md](tasks.md).

## Docker

Click the whale to see local containers grouped by Compose project, inspect images and volumes, and open published ports. The panel works with Docker Desktop, Colima, OrbStack, Podman and Rancher Desktop. It can control the runtime when available and open logs or a shell in Terminal when the Docker CLI is installed.

## Local servers
The **Local servers** item (a server rack icon with a count) lists what is listening on a port on your Mac: Next.js, Vite, Django, Postgres, Redis and more. One row per server, titled with its project. Apps come first and databases after, under a small label when both are running; the newest is on top in each.
- The title is the project, or the app's folder in a monorepo (`mission-control`, with the repo on the second line). The second line says what it is and how long it has been running. Hover for the command, folder, memory and every port. A Wi-Fi mark means other devices on your network can reach it.
- Click the port to open `localhost` in the browser. For a database, the click copies its address (`postgresql://localhost:5432`).
- The stop button sends a normal quit to the server and to the `npm run dev` above it, so the terminal returns to its prompt. If it does not stop within a few seconds, the row offers Force Quit. **Stop all** asks before stopping every server.
- The ⋯ menu (on hover) and the right-click menu of a row open its folder in your code editor (Cursor, VS Code, Zed or Windsurf), Terminal or Finder.
- The project is the folder's git repository, or its closest package folder. A database whose data lives elsewhere (`~/.local/share/shop-pg`) joins the project with that name (`shop`) in a folder where your other projects run. Databases with no project, like a Homebrew service, show what they are and go last.
- macOS services, desktop app helpers, AI agents and Docker (which has its own panel) are left out.
- It reads only your own processes with libproc: no admin password, no `lsof`. It scans every 10 seconds, and every 2 seconds while the panel is open. Hiding the item stops the scan.

## Projects

**Activity** opens first. **Needs attention** shows failed production deploy attempts, new high-priority Sentry issues in production, failed default-branch checks, and your blocked pull requests. **To review** shows direct requests updated in the past 14 days, oldest first, once the pull request is out of draft. **Your PRs** shows open pull requests updated in the past 30 days. GitHub must confirm the current commit is ready before Cala marks it ready to merge. Empty groups stay hidden.

- Expand a row to open the exact failed check, deployment log, Sentry issue, PR diff, or a ready preview of the current commit. Copy a branch or link, or snooze a review until 09:00 local time tomorrow. Undo from the confirmation or from **Snoozed reviews** in Repos.
- **Repos** shows pinned repositories and repositories with a push in the past 30 days. Incidents from older repositories still appear in Activity. Expand a repo to pin it, see the default branch and production status, or open the CI run. When Cala verifies a single local clone by its GitHub origin, you can open it in the editor selected in Projects settings. Cala looks in known project folders and the additional folders in Disk settings. Repos also links to direct review requests older than 14 days.
- Open **Settings → Integrations** to check your GitHub CLI session or connect Vercel and Sentry. The Vercel and Sentry pages explain how to create a token and which permissions to choose. Cala tests each new token before storing it in the macOS Keychain, including issue read access for Sentry. Use **Check connection** to test a saved token. If a token stops working, the Projects panel links to its integration settings. Tokens saved by Cala 1.5.31 or earlier would make macOS ask for the login keychain password, so Cala asks you instead, once per provider, to paste the token again; after that no Keychain window appears, also after updates.
- Vercel and CI failures stay in Activity for up to seven days. Sentry shows unresolved high-priority errors first seen in the `production` environment within 24 hours.
- The code icon shows a count only when something needs action. It counts current incidents, unsnoozed review requests, and ready PRs once each. The icon turns red for critical failures and amber for other incidents. The tooltip reports partial data.
- Projects refreshes every two minutes while visible in the bar or More. Opening the panel also refreshes after 20 seconds since the last attempt. The footer shows source status. Cala flags refresh errors immediately and marks data stale after ten minutes.
- With macOS notification permission, Cala can alert you when your PR checks or default-branch checks start failing after the first GitHub read, or a production deploy starts failing after the first successful read of that Vercel project. Turn alerts off in **Settings → Tray → Projects**.

## Tray layout and the "^" panel
Press and drag a tray icon in the bar to change its saved order. Right-click or Control-click an item in the bar for **Move to More** or **Hide**, or an item in More (⌃) for **Move to bar** or **Hide**. Both menus include **Tray settings…**. Right-clicking the More button opens the bar’s general menu. Tray values (battery, disk, usage, counts) always stay on one line under their icon.

In Settings → **Tray**, drag an item by its handle to reorder it or move it between **In the bar**, **In More** and **Hidden**. The native list shows an insertion line and previews the whole row. The first slot in each group and empty groups accept drops. Group headings show counts and stay in place. Right-click a row to change its group or move it up or down. Click a row with a chevron anywhere outside its handle to open its detail. Use the back row to return to the tray list. **Reset order and placement…** restores the default order and locations. By default Wi-Fi, volume, Claude & Codex, CPU and memory, Disk, detected Docker, Local servers, Projects when GitHub CLI is installed or a source is connected, configured Mail, connected Tasks and battery are on the bar in that order. Keyboard, Bluetooth, brightness, user, Downloads and Trash are in More. The chevron appears when More contains items and opens them drawn exactly as on the bar (same icon, number and size, name on hover), in a grid of equal-width columns (Claude & Codex uses one slot per available provider), six per row by default. Drag an icon inside More to reorder it, as on the bar: it follows the mouse and the others slide aside. In every tray panel the pointing hand shows only over things you can click (Mail keeps its own cursor). **Icons per row in More** (3–10) sets that number; the panel is as wide as one row. The old Disk and CPU and memory visibility preferences are fallbacks for items without an explicit placement.

## Downloads and Trash
- **Descargas:** a panel with the 10 most recent downloads (icon, name, size, age; unfinished `.crdownload` / `.download` / `.part` files are skipped). Click opens a file, the magnifier shows it in Finder, and "Abrir carpeta Descargas" opens the folder. macOS asks once for permission to read the Downloads folder.
- **Papelera:** shows the number of items and offers "Abrir Papelera" and "Vaciar Papelera…" (confirmation first, Cancel is the default; afterwards it reports how much space was freed). macOS protects the Trash folder, so Cala counts and empties it through Finder (AppleScript); macOS asks once to let Cala control Finder. The size in GB is not available without Full Disk Access, which Cala does not request.
- **Limpiar espacio** has a "Papelera" section with "Vaciar la Papelera": when Cala may already control Finder the Trash is counted on its own as the window opens (checked without prompting); otherwise "Permitir y contar" counts it and that is when the permission prompt appears, never on opening the window, tick it like any other item, and it is part of the same confirmation.

## Hiding the macOS menu bar
Settings → Taskbar → **macOS menu bar**. macOS cannot remove the menu bar, only auto-hide it: with the switch on it slides away everywhere (desktop and full screen) and reappears when the pointer touches the top edge, so the app menus (File, Edit…) and its icons stay reachable. It writes the same preferences System Settings → Control Center → "Automatically hide and show the menu bar" writes (`AutoHideMenuBarOption`, `_HIHideMenuBar`, `AppleMenuBarVisibleInFullscreen`; undocumented) and posts the two notifications that apply the change live. The previous values are saved and restored exactly when you turn the switch off and, by default, when Cala quits ("Restore the menu bar when quitting Cala"). If the bar ever stays hidden, set it back in System Settings → Control Center → "Automatically hide and show the menu bar".

### Hiding only the macOS icons Cala replaces
Settings → Taskbar → macOS menu bar lists the right-hand macOS icons that can be hidden and that Cala already covers: **Wi-Fi, Battery, Fast User Switching and the keyboard-language icon ("ES")**, each with its own switch (the language icon uses `com.apple.TextInputMenu visible`, then SystemUIServer is restarted). The app menus on the left (File, Edit…) are never touched. It sets the same per-host module value System Settings → "Show in Menu Bar" sets (`com.apple.controlcenter`: 18 shown, 24 not shown) and restarts ControlCenter so it is re-read (the `NSStatusItem VisibleCC …` keys cannot be used: ControlCenter rewrites them when it quits). Each icon's original value is saved and put back when you switch it off and, by default, when Cala quits. The clock cannot be hidden (macOS always shows it), and the Control Center and Spotlight icons did not respond to this mechanism. Under the switches the settings pane lists the icons of other apps that are still on the bar (found through Accessibility, `AXExtrasMenuBar`), with a button to open System Settings → Menu Bar, where macOS lets you allow or block them; each app also has its own "show in menu bar" option. `notifyutil -p local.cala.listMenuBarExtras` writes the same list, with owner apps, to the debug log.

## Reporting problems and crashes (beta)
- **Report a Problem…** is available from the bar's right-click menu and Settings → Help and diagnostics. The preview shows your message, optional contact email and any technical details you choose to include. Cala sends your message and email as shown.
- **Technical details** include app and macOS versions, basic device and permission information, and recent structured activity such as app start and request status. They contain no Google Tasks or Calendar data.
- **Crashes:** When Cala reopens after a crash, it asks by default so you can review the report and decide whether to send it. The report includes selected crash details, such as the exception and the crashed thread's stack, plus recent structured activity from before the crash. You can also choose automatic sending or turn off crash reports in Settings → Help and diagnostics → Advanced options.
- **Where it goes:** a Sentry project, over its HTTP envelope API (no SDK, no background activity; nothing is sent without pressing Enviar or choosing "Enviar sin preguntar"). The DSN is not in the repository: `CALA_SENTRY_DSN=https://… ./install.sh` (or `./build.sh`) writes it into the app's Info.plist (`CalaSentryDSN`). Without it the window opens but Enviar stays disabled and says sending is not enabled in that build. In the Sentry project enable **"Prevent Storing of IP Addresses"** so that the sender's IP is not kept.

## Cala's own windows on the bar
While Settings, "Reportar un problema" or "Limpiar espacio" is open, **Cala** appears on the bar with its icon and the usual running indicator, so a window hidden behind others is never forgotten. Clicking it brings the window forward (or minimizes it if it is the only one and already in front), hovering shows previews, and it disappears when the last window closes. Only real windows count, not the bar or its panels. It cannot be pinned.

## Automatic relaunch after a crash
Cala reopens itself within a couple of seconds if it crashes or is force-quit (Settings → Help and diagnostics → Advanced options → **Reopen Cala if it quits on its own**, on by default). A crashed process cannot restart itself, so at launch Cala starts a tiny detached shell script (`~/Library/Application Support/Cala/watchdog.sh`) that watches its pid. A normal quit (Salir de Cala, logout, shutdown, the installer) writes a `clean-exit-<pid>` marker first, and then the script does nothing; without the marker it opens Cala again. It gives up after 3 relaunches in 2 minutes (`relaunch-times`), so a crash at startup cannot loop forever. Switching the setting off writes a `no-relaunch` file that the running script respects. After an abnormal end, the next launch also keeps looking for the crash report for up to 90 s (macOS writes it a few seconds after the crash) so the "Ver y enviar…" prompt still appears. Force quit counts as abnormal: if you really want Cala gone, use "Salir de Cala".

## "Recomendamos reiniciar"
Restart advice appears in a separate **Mantenimiento** row when a reason applies. The row summarizes the leading reason, shows a count of additional reasons when applicable and marks strong advice with an orange dot on the row and the tray gauge. It opens **Por qué conviene reiniciar**, with the reasons, **Revisado y está bien**, and actions to restart with confirmation or open Software Update as appropriate. **Más tarde** hides the advice for three days unless memory pressure becomes critical. In Settings → Tray → **CPU and memory**, switch off **Suggest restarting the Mac**.

When the reasons need more space, they scroll within the page. **N motivos más ↓** indicates reasons below the visible area. The action buttons stay in view, with any Finder permission message fixed above them.

Reasons include a pending macOS update that requires a restart, 14+ days of uptime (strong at 30), swap at or above the greater of 4 GiB and 25% of RAM with 3+ days of uptime, compressed memory at or above 35% with 3+ days of uptime, 10+ minutes of elevated memory pressure, and under 15% free disk space with 4+ GiB of allocated swap.

## Guidance in the system panel
The panel shows one message at a time, as a card right under the **Sistema** title and above the three meters (**Procesador**, **Memoria**, **Energía**). Nothing appears there when everything is normal. Higher severity wins. At the same severity, memory comes first, then heat, then CPU. A short CPU spike, a processor that has been busy for a while, or Low Power Mode can show a neutral note.

- **Normal.** A CPU spike can show as busy before it reaches 45 seconds. Under 15 seconds the note says **Pico momentáneo**; from 15 to 45 seconds it says **Lleva un rato ocupado**. High memory pressure under two minutes can show as **Justa** with a neutral status. A fair thermal state reads **Elevada** with a neutral dot.
- **Amber.** CPU at or above 75% on the smoothed reading for 45 seconds, high memory pressure for two minutes, serious thermal state (**Alta**), or a critical memory or thermal reading that has yet to reach the red threshold.
- **Red.** Memory pressure that stays critical for at least one minute or a thermal state that stays critical for at least two minutes (**Crítica**). Sustained CPU load stays amber. The tray gauge uses the same severity.

**Lo que más usa** has three tabs: **Procesador**, **Memoria** and **Energía**. Energía ranks apps by an energy impact score computed from `proc_pid_rusage` deltas: 100 × (CPU seconds + 0.0002 × wakeups) per second, so one busy core scores 100. Load from processes Cala cannot read counts as processor time in **Sistema y otros**. The **Energía** meter follows the same pattern as the others: the title with the thermal state under it (**Normal**, **Elevada**, **Alta**, **Crítica**) and, on the right, the total score with the suffix **de impacto**. That total is what the tab's rows add up to. Its line is sampled in the background about every 5 seconds from `proc_pid_rusage` (no spawned processes) and kept while the panel is closed, so it is continuous like the processor and memory lines. The tab's per-process list still needs the panel to be open, and its first scan after opening shows the loading skeleton: until two scans give per-process deltas, the **Procesador** and **Energía** lists do not attribute the whole load to **Sistema y otros**. When heat leads, the panel opens on Energía and the card names what uses the most energy, offering **Cerrar** only for an eligible app.

For sustained CPU load, the message distinguishes how long the Mac has been busy from which group leads in the latest valid reading. A group is singled out when it accounts for at least 10 percentage points and a quarter of the total, provided less than half of the load is unattributed. While sustained CPU guidance is waiting for a valid reading, its card shows a loading placeholder. If at least half the load is unattributed, Cala says it could come from macOS or another account and suggests waiting a few minutes, then opening **Monitor de Actividad** if it persists. When the load is attributable but no group meets the threshold, the message describes it as spread across processes.

The panel’s **Cerrar** button is available for a single eligible app instance and asks for confirmation. For a standalone tool with a known launcher, **Ir a** brings that app forward. Memory guidance prefers the largest eligible app and shows its footprint.

## Developer checks and system panel fixtures
From the repository root, run every `scripts/check-*.sh`. See [architecture.md](architecture.md#automated-checks) for the check inventory, including `scripts/check-settings.sh` and `scripts/check-statusline.sh`. To render the sample panels in light and dark mode, build and run the debug executable:

```sh
swift build && .build/debug/Cala --render-system "$TMPDIR/cala-system" -AppleLanguages '(es)'
```

Use `'(en)'` for English. To open the live panel in a running Cala instance, use `notifyutil -p local.cala.openSystemPanel`.
