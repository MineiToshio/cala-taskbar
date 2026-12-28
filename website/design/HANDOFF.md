# Cala website implementation handoff

**Owner approval · v12 · 2026-12-01.** The approved prototype is [index.html](index.html) as of `79c6217`, including `14b6cca` and `42cdd0e`. The [archived baseline](archive/v12-approved-index.html) keeps that version with its icon path relative to `archive/`. Use this handoff for implementation. [DESIGN.md](DESIGN.md) records the visual system by round, [NOTES.md](NOTES.md) records iteration history and decisions, and [INVENTORY-v8.md](INVENTORY-v8.md#13-filas-v9) contains claim and behavior evidence through v12. Use the live v12 when an earlier description differs.

## Owner decisions (2026-12-01)

- **Icons (D6).** Replace the Apple, Chrome and Slack app icons with original icons for fictional apps. Keep the same sizes and make the new icons recognizable and polished.
- **Domain and sharing.** Publish at `https://cala.pandatrack.app/`. The mobile “Copy link” button copies the website URL.
- **Download and version.** Keep the app version off the site. The Download button uses a stable GitHub latest-release URL that fetches the latest DMG. Releases need no site update for the download. Update replicas and features manually.
- **Release flow.** During implementation, add a release-script reminder to “review the website” when release notes contain user-visible changes.
- **Download verification.** Before launch, test the exact public DMG on clean Macs running macOS 14 and macOS 15 or later. Confirm the public build includes `CALA_SENTRY_DSN`. A successful build alone does not confirm this since [release.sh](../../scripts/release.sh#L163) only warns when it is missing. Write the install steps from what you observe.
- **Google Tasks and Calendar.** Prepare launch copy and demos for approved Google OAuth access. Cala is being submitted for verification. Have the site ready to launch as soon as Google approves it. Publish Privacy and Terms on the verified domain and link both from the homepage for verification.
- **Error reports.** Option B: Cala asks before sending a crash report by default (“Ask me”), with options for “Send without asking” and “Never send”, and users can send a report manually via “Report a problem”. Cala sends both kinds of reports only to Sentry, and starting with 1.5.8 it removes all Google user data, including Google Tasks and Calendar identifiers and titles, Google account emails, and Google tokens, before sending.
- **Accessibility.** Complete a full VoiceOver, keyboard and real-device pass before publishing.
- **Analytics.** Use a separate PostHog project or key for the website. The Cala app has no analytics. Use cookieless `persistence: "memory"` with no cookie banner and set `person_profiles: "identified_only"`. Turn off session recording and autocapture. Track only pageviews, referrer and Download clicks. Send events to the US host through a first-party `/ingest` proxy, following PandaTrack’s `next.config.ts:47–52` and `src/instrumentation-client.ts:51–58`.
- **Legal pages.** Publish a Privacy Policy at `/en/privacy` and `/es/privacidad` and short Terms at `/en/terms` and `/es/terminos`. Link both pages from the homepage and footer in each language. Use PandaTrack as the controller and `hello@pandatrack.app` as the contact (PandaTrack’s `SUPPORT_CONTACT_EMAIL`). The Terms refer to the [PolyForm Noncommercial 1.0.0 license](../../LICENSE) and state “as is, no warranty”. Check the disclosures against the code, including what stays on the Mac, opt-in Sentry reports, Google data use under Limited Use, and the website’s PostHog setup. Recommend lawyer review. This handoff is not legal advice.
- **D1.** The agent closed “Y no has puesto la…”. Approved v12 covers it.
- **Other v12 choices.** Keep the icon-size control, the depicted 1512 × 982 display, Join inside Calendar on mobile, the Tray panel only, the Mail launch animation, and the Widgets name and four groups. Use the welcome capture when ready and keep the steps until then. Use screenshots first for internal comparison, keep Zones demo-only, and re-check Projects against the app. Keep automatic previews off on load and start with System closed. End the tour on Calendar then CPU. Keep the sample-data label, System appearance, left icon alignment, and favicon and OG image derived from the Cala icon.

## Approved page and demos

| Section | What to preserve |
| --- | --- |
| Header and hero `#intro` | EN/ES and section navigation, centered headline and DMG/tour actions above the full-width sample desktop. The live bar and windows support preview and Peek, focus, title-bar drag, zoom, minimize/restore, close, app menus, show desktop, and tray panels. Start, external launches and similar actions use anchored, localized Demo notices. The pinned sample windows supply the thumbnails. |
| Hero tour | Start on request in the hero action cell. Bring Finder’s Documents forward, hold Option and tap Tab twice to select Terminal, Shift-drag Documents into a Zone, then open Calendar from the clock and CPU & Memory from its face or via More. Show keycaps and anchored cues, preserve pause/resume and restart, and hand control back on interaction or exit. The arrival hint can glide to Finder once without clicking. |
| Features `#features` | Three chapters each have one prompt and a Show demo/Stop control. **Taskbar** shows both Safari previews, peeks at each and brings the selected window forward. **Option + Tab** cycles and commits on release, with focused keyboard input, search and on-screen keycaps. **Zones** lets visitors Shift-drag, switch layout from the strip and snap to a region, with touch and keyboard paths. If the guided strip is unavailable, the demo still chooses the layout and snaps. |
| Widgets `#widgets` | 21 equal square tiles (7 columns × 3 rows at catalog widths of 600 px or more, 3 columns × 7 rows below) with All, Your day, Development, Your Mac and Quick controls filters. A tile opens its own interactive panel in a sheet, with a larger face, its benefit/requirements, previous/next and a close action. Keep `#widgets?w=<id>` deep links. **Settings → Tray** opens a separate sheet with synchronized Bar/More/Hidden placement, drag/tap/keyboard moves, a More column count of 3–10 and an on/off toggle. Placement, columns and the toggle persist across reloads. Confirming Reset restores Cala’s native order and preserves the column count and toggle. With Tray on, the clock stays in place and Join depends on the meeting and scene. |
| Setup `#setup` | The live Taskbar style and previews card adjusts transparency, icon size, preview delay and width, nine themes, left/center alignment and icon order. Keep reset confirmation and Demo notices for Hide the macOS Dock, Also use Command + Tab and Hide the entire menu bar. |
| Installation `#install` | GitHub DMG and bilingual guides, numbered install steps and first-launch module selection. Keep the mobile copy-link flow and its manual fallback. |
| Permissions `#permissions` | Seven selectable permissions with a purpose, With/Without state and a disclosure for when Cala asks. Show window snap for Accessibility, Safari thumbnail/app icon for Screen Recording, agenda for Calendar, network and device states for Location and Bluetooth, Trash access for Finder and a sample quota notice for Notifications. Tell visitors where to grant permissions later in Cala Settings → Permissions. |
| Privacy `#privacy`, FAQ `#faq` and footer | Keep the on-device list, four disclosure rows for quotas, Join, reports and updates, and the Technical details disclosure with conditional service and credential flows. Preserve FAQ accordions, download, source and support destinations and the license link. |

**Shared menus.** Preserve recent items, Terminal profiles wherever Terminal is present, pin/unpin and the other supported sample app-menu actions. In each scene, Hide bar automatically explains the feature with a notice and keeps the demo bar visible.

The widget panels are executable references in [panels.js](src/panels.js), [scenes.js](src/scenes.js) and [widgets.js](src/widgets.js). Your day covers Calendar month navigation and agenda/Join, Mail reading and selection actions, and Tasks list and task edits. Development covers quota refresh, Neon’s Free plan usage by project, Projects activity/repos and review details, Servers addresses and stop actions, and Docker engine, container, image and volume states. Your Mac covers System metrics and details, Disk measurement, Battery/Low Power Mode, Downloads actions, and Trash with Finder permissions and confirmation. Quick controls cover Wi-Fi, Bluetooth, volume, brightness, keyboard input and user profiles. Keep actions inside the sample and announce the destinations for operations Cala would perform on the Mac.

## Sources of truth and constraints

| Concern | Use |
| --- | --- |
| Site styling and tokens | [tokens.css](tokens.css) and [tokens.json](tokens.json) export the v12 CSS and DTCG values. Their description headers date to earlier rounds. [replicas.css](src/replicas.css) and the actual v12 render cover composition and responsive states that need full rules. [icons.svg](icons.svg) is the exported sprite, with scene symbols in [src/symbols.svg](src/symbols.svg). |
| Copy and claims | Start from the [English](i18n/en.json) and [Spanish](i18n/es.json) dictionaries. Check claims, strings and sample content against the [V8–V12 backing tables](INVENTORY-v8.md#10-tabla-de-respaldo). [native.tsv](src/native.tsv) maps native keys to the app, and [native-evidence.md](src/native-evidence.md) resolves EN/ES and Swift file:line citations. The current app source and release notes govern product claims. |
| Replica geometry | Use `native.tsv` and its Swift references for labels and controls. For dimensions/layout, use the Swift citations in the [inventory](INVENTORY-v8.md#filas-v12), the [replica contract](replica-contract.cjs) and v12’s [CSS](src/replicas.css) and [scene logic](src/scenes.js). Examples include `Config.swift:17,217`, `Preview.swift:85,244–245`, `Switcher.swift:60–80` and `Settings/BarSettings.swift:103–124`. Resolve files under `Sources/Cala/` and re-check line numbers against the target version. v12 depicts 1512 × 982 at `s = clamp(0.42, min(width / 1512, height / 934), 1)`. Preview thumbnails default to `420 × s` with aspect `.62`. Settings can change the base width, and on mobile the thumbnails narrow as needed to fit side by side. Switcher cards cap at `360 × s` with aspect `.625` and shrink to fit by native layout rules. [Preview sizing](src/scenes.js#L885) |
| Timing | App motions and cadences are in `uiTiming` in [scenes.js](src/scenes.js) and the [contract](replica-contract.cjs), with Swift evidence. Preview open/close is 50/300 ms, Peek/restore 40/150 ms, and Join/agenda refresh 15/60 s. For site demos use `travel`, `tourPace` and `hudTiming` in [tour.js](src/tour.js) and the same contract. Travel starts at `clamp(650, 400 + 0.8 × distance, 1500)` ms with `cubic-bezier(.45,0,.25,1)`, sampled at 16 ms and capped at 700 px/s per segment. Check the measured ceiling of 1000 px/s, guided drag peak of 450 px/s, 600 ms caption lead, 400 ms settle, 140 ms press, 1.4 s result hold and 300 ms between steps. The tour takes about 25 s of active wall-clock time. Callouts stay 4 s (3 s on mobile) with pause on hover, and keycaps linger 500 ms. |

- Maintain EN/ES parity in copy, interpolated values, notices, menus, permission states, labels and live announcements. Switching language updates already-open scenes and uses a shared locale for the clock, date and Calendar.
- Use the navy/mint horizon, system type, square-edged bar, 8 px site controls and 12 px site cards. The site chrome excludes cream backgrounds, pill buttons, decorative 01/02/03 numbering, purple gradients, generic rows of three icon cards and glassmorphism. Native replica themes, materials and shapes follow Cala.
- Use verified figures and current native captures for product evidence. Label simulated files, meetings, readings and UI as examples. Use the prototype’s rendered replicas for interaction and leave missing screenshots out until captured.
- Honor `prefers-reduced-motion` with Back/Next tour steps, static useful demo states and paused sample ticker. Keep visible focus, keyboard/touch equivalents, sheet focus containment and restoration, Escape, accessible names/announcements, and on-screen controls when the OS takes Option + Tab. Keep the keyboard shortcuts demonstrated by the prototype scoped to their scene.
- Preserve automatic light/dark modes for the site, sample windows, panels and sheets. Keep the replica’s System and named bar themes distinct from the site’s color scheme.
- At phone widths keep the 56 px header with menu and compact notices (48 px maximum). The hero uses four pinned apps, puts enabled tray items in More and hides Join from the bar. Tap Finder and the clock directly. Hold Safari 450 ms for a preview and hold another 600 ms for its app menu. Feature and Setup scenes use their own smaller app and tray selections. Zones shows full-width Documents with a strip of Notes. Keep the phone widget grid at three columns of equal squares, every filter visible and the panels contained in a bottom sheet. The widget sheet shows the selected widget or Calendar via the clock. The Tray settings sheet has its own compact bar without pinned apps. Check 320 px width, 200% root font size and short viewports for clipping and overflow.
- Preserve navigation history and the v12 aliases, especially `#feature-tray` → `#widgets` and `#themes` → `#setup`. [Hash routing](src/scenes.js)

## Build and verify the prototype

Run from the repository root with Python 3, Node, Git and Playwright. The `CALA_PLAYWRIGHT_MODULE` value is the Playwright **package directory**. Use the installed equivalent if the owner’s path in NOTES differs. Install the browser via that same package if needed. `CALA_CHROMIUM_ARGS` is a JSON array. The flags below reproduce the documented runs. `CALA_CHROMIUM_EXECUTABLE` optionally overrides the browser for `verify-tokens.cjs`.

```sh
export CALA_PLAYWRIGHT_MODULE="$HOME"/.npm/_npx/<hash>/node_modules/playwright
export CALA_CHROMIUM_ARGS='["--single-process","--no-zygote"]'
node "$CALA_PLAYWRIGHT_MODULE/cli.js" install chromium --only-shell  # if needed

python3 website/design/src/build.py       # rewrites index.html, i18n/{en,es}.json and src/native-evidence.md
node website/design/src/export-tokens.cjs  # rewrites tokens.css and tokens.json from that HTML
node website/design/verify-tokens.cjs      # expect zero discrepancies
python3 website/design/tests/verify-strings.py
python3 website/design/tests/verify-mutations.py
```

Use a disposable checkout of the approved revision for reproduction (`build.py` reads `archive/v8-index.html` and tracked files under `Sources/Cala`). The mutation test temporarily edits generated HTML and token exports and restores them. For a read-only check of the approved files, run the token and string verifiers directly. Earlier scratchpad commands in NOTES are historical.

In a second terminal, serve the prototype from the repo root. Leave the server running for browser checks and stop it with Ctrl+C when done.

```sh
python3 -m http.server 8765 --bind 127.0.0.1 --directory website/design
```

Run the browser checks in the shell with the exported variables.

```sh
cala_v12_url=http://127.0.0.1:8765/index.html
(
  set -e
  for cala_suite in matrix windows edges scroll tour tour-pace \
    v11-hero-frames v11-preview v11-tour-widgets v11-callouts v11-keys v11-features \
    v12-autohide v12-mobile v12-content v12-sizes v12-keys v12-pacing \
    v12-widgets v12-setup v12-privacy-permissions v12-zones-demo; do
    node "website/design/tests/$cala_suite.cjs" "$cala_v12_url" chromium
  done

  cala_v12_qa=$(mktemp -d /tmp/cala-v12-qa.XXXXXX)
  node website/design/tests/performance.cjs "$cala_v12_url" "$cala_v12_qa/performance.json"
  node website/design/tests/baseline.cjs "$cala_v12_url" website/design "$cala_v12_qa/baseline.json"
  node website/design/tests/v8-parity.cjs http://127.0.0.1:8765/
)
```

`depth.cjs` and `references.cjs` are historical. They depend on the old Tray scene (`[data-scene=tray]`) and, for `references.cjs`, the old Tray disclosure (`#tray-disclosure`). The v8 parity suite takes the server’s base URL and appends its own archive path.

For cross-engine suites, use `webkit` in place of `chromium` and point `CALA_WEBKIT` to a compatible Playwright WebKit executable if needed. `node website/design/tests/webkit-locked.cjs "$cala_v12_url"` uses DOM input to diagnose a locked Mac. Run full input checks in an unlocked session and verify touch and VoiceOver on real devices.

If the environment denies binding a local port, the layout matrix also runs directly against the self-contained HTML.

```sh
node website/design/tests/matrix.cjs "file://$PWD/website/design/index.html" chromium
```

## Production verification

| Keep in production | Prototype scaffolding to retire or adapt |
| --- | --- |
| Port `verify-strings.py` for key and placeholder parity, rendered copy and claim backing. Port `verify-tokens.cjs` and `replica-contract.cjs` for usable exports, real computed geometry, motion/cadences, theme/contrast and Swift evidence. Keep the regression cases from `verify-mutations.py` for values and effective timings. | Replace assertions on inline translation delimiters, archived icon paths, literal JS fragments and exact generated CSS selectors with checks on production output and behavior. `src/build.py` and `src/export-tokens.cjs` reproduce the prototype. The current mutation harness targets its generated files. |
| Port `matrix`, `scroll`, `windows`, `edges`, `tour`, the v11 checks that still apply, and v12 behavior suites to the production URL. Preserve the `tour-pace` and `v12-pacing` wall-clock checks, reduced-motion cases, keyboard/touch paths, deep links and focus restoration. | `v8-parity` runs against archive history. `webkit-locked` is a diagnostic. `_v12lib.cjs` supplies the prototype’s launch/watch helpers. |
| Keep layout stability and control hit testing, first-interaction and frame performance checks from `performance` and `baseline`, and visual comparison against the approved baseline and native references. | The historical `depth` and `references` scripts provide examples for new layout-stability and capture checks against the current scenes. Update single-file gzip assumptions and fixed local fixture paths for production assets and URLs. Keep local v8–v12 fixtures and scratch captures outside the deployed bundle. |

## Owner decision checklist and launch blockers

- [x] **D6 decided.** Use original fictional-app icons in production.
- [x] **D1 and remaining v12 choices decided.** Use the approved behavior and capture scope above.
- [x] **Launch decisions confirmed.** Domain, mobile copy link, downloads, Google access, reporting, accessibility, release flow, analytics and legal pages follow the owner decisions above.
- [ ] Replace the provisional app icons in the production site.
- [ ] Capture the welcome screen with test data when ready. Use the approved steps in the meantime. Re-check `tray-projects` against the native panel. [Capture inventory](INVENTORY-v8.md#9-capturas-pendientes)
- [ ] Verify the exact public DMG’s signature and notarization, test it on clean macOS 14 and 15+ installs, confirm `CALA_SENTRY_DSN` and write the observed install steps. Review the historical Dock, edge, alert, connector and permission discrepancies against current code. [Release checks and evidence](INVENTORY-v8.md#7-contradicciones-de-docs-frente-a-código)
- [ ] Publish the bilingual legal pages on the verified domain and confirm Google OAuth approval before launching the site.
- [ ] Complete the full VoiceOver, keyboard and real-device pass before publishing.
- [ ] During implementation, add the release-flow reminder to review the website when release notes contain user-visible changes.

## Technical choices (decided)

| Choice | Decision |
| --- | --- |
| Build | Next.js App Router with static export. Pre-render the content into HTML with no application server. Include metadata, `SoftwareApplication` JSON-LD, a sitemap, `robots.txt` and `llms.txt` for search and AI indexing. |
| Hosting | Vercel on the owner’s existing Pro plan. The owner adds the DNS record on `pandatrack.app` at deploy time. Configure the first-party PostHog proxy on Vercel. |
| Language URLs | Serve `/en/` and `/es/` with reciprocal `hreflang` links and an `x-default`. Redirect the root by browser language. |
| Repository | Keep the app untouched at the root of this repository. Keep `website/design/` as the frozen approved v12 reference and build the Next.js site in `website/site/`. Use `docs/releases/` as the single source of release notes. |
| Download target | Use a stable GitHub latest-release URL that downloads the latest DMG. Omit the app version from the site. |

## Changes since app 1.5.4

This list uses the inventory’s approximate app 1.5.4 cutoff and covers the release notes present through 1.5.7. Apply these changes to the corresponding production claims and demos.

- **1.5.5 · Panel shape and click-away.** Use one rounded border on all four corners for widgets, window previews, the app-name hover label and the switcher. A click on the clipped corner of an open widget closes it as an outside click. [EN](../../docs/releases/1.5.5.en.md#L3) · [ES](../../docs/releases/1.5.5.es.md#L3)
- **1.5.5 · Input monitoring.** Cala pauses keyboard/pointer monitoring in inactive Mac accounts. Reflect this if explaining fast user switching or Accessibility/input monitoring. The improved menu-delay diagnostics in the same release are a support change and need no demo or feature claim. [EN](../../docs/releases/1.5.5.en.md#L5) · [ES](../../docs/releases/1.5.5.es.md#L5)
- **1.5.6 · Context menus and VoiceOver.** Right-click menus open above their icon or widget to keep the item and its hover highlight visible, with a below-item fallback when space is tight. Mail, Tasks and Servers menus also open with VoiceOver. Carry this into replicas and accessibility checks. 1.5.7 repeats both changes. [1.5.6 EN](../../docs/releases/1.5.6.en.md) · [ES](../../docs/releases/1.5.6.es.md) · [1.5.7 EN](../../docs/releases/1.5.7.en.md) · [ES](../../docs/releases/1.5.7.es.md)
- **1.5.7 · AI plan usage.** The Resets tab lists available Codex and Claude limit resets, including Fable, with expiry dates ordered soonest first. Codex resets can be used in Cala after confirmation. Claude resets open on claude.ai. Update the usage widget and review the related connection and data claims in Privacy against the app. [EN](../../docs/releases/1.5.7.en.md#L4) · [ES](../../docs/releases/1.5.7.es.md#L4)
- **1.5.7 · Docker.** The widget starts/stops the engine without opening the Docker Desktop window. If a Docker setting still opens the window, the widget names the setting to turn off. On failure it shows the specific error. Update the Docker panel, copy and demo states. [EN](../../docs/releases/1.5.7.en.md#L5) · [ES](../../docs/releases/1.5.7.es.md#L5)

## Keep claims in sync with Cala

For each release, compare [the backing inventory](INVENTORY-v8.md#10-tabla-de-respaldo) with [Sources/Cala](../../Sources/Cala) and [both languages of the release notes](../../docs/releases). Re-check every affected string, geometry, timing, limit, requirement and conditional privacy flow. Record the app version, current Swift file:line and release note with each changed claim. Update EN and ES together, refresh native captures with test data when needed, and rerun copy, token and browser checks. Keep the approved archive as the design baseline.

The last full-site sync covers app 1.5.18. Weather was synced separately through 1.5.20. Site strings live in `website/site/src/i18n/{en,es}.json`.

- **1.5.75–1.5.76 · Neon.** The production catalog shows the remaining Free plan transfer and compute by project, using fictional readings and the thin icon. The item appears after connecting Neon in Settings → Integrations with a signed-in Neon CLI. The initial web demo places it in More. [Tray and panel](../../Sources/Cala/NeonQuotaViews.swift#L127) · [Thin icon](../../Sources/Cala/NeonMark.swift#L3) · [Settings](../../Sources/Cala/Settings/NeonSettings.swift#L46) · [1.5.75 EN](../../docs/releases/1.5.75.en.md) · [ES](../../docs/releases/1.5.75.es.md) · [1.5.76 EN](../../docs/releases/1.5.76.en.md) · [ES](../../docs/releases/1.5.76.es.md)

- **1.5.20 · Weather.** The catalog demos Lima with current conditions, today’s high and low, feels-like temperature, six hourly columns, a seven-day forecast starting today, and tiles for UV index, humidity, wind and cloud cover. The panel and bar share colored condition icons. Celsius pairs with km/h and Fahrenheit with mph. The FAQ explains how to move Weather from Hidden to the bar. Since 1.5.18, Weather uses the Mac’s approximate location by default and keeps previously chosen cities. [App panel](../../Sources/Cala/WeatherViews.swift#L190) · [1.5.20 EN](../../docs/releases/1.5.20.en.md) · [ES](../../docs/releases/1.5.20.es.md)

- **1.5.15–1.5.16 · Switch Profile on macOS 27.** The User widget’s requirement now says to enable the login helper once per Mac in Settings → Tray → User with an administrator password, so the login screen selects the chosen account (`v9.widget.user.needs`). [1.5.15 EN](../../docs/releases/1.5.15.en.md) · [ES](../../docs/releases/1.5.15.es.md) · [1.5.16 EN](../../docs/releases/1.5.16.en.md) · [ES](../../docs/releases/1.5.16.es.md) · `Settings/TraySettings.swift:268–340`
- **1.5.15 · Uninstall.** The FAQ answer says uninstalling removes the login helper if it was enabled (`uninstallA`). `Lifecycle.swift:217–219`
- **No site change.** 1.5.9 (no blank preview for hidden windows), 1.5.10–1.5.11 (right-click while dragging, screens with zones Off, tiled and overlay windows), 1.5.12 (app-data prompts, menu bar panel click-away, “Other icons that are still there”) and 1.5.12–1.5.14 (interim Switch Profile paths, superseded by 1.5.15) fix or change behavior that the site’s copy, demos, replicas, FAQ and legal pages do not show or describe.
- **Download.** The Download button uses `releases/latest/download/Cala.dmg`; the footer Releases link keeps the releases page (`website/site/src/site.ts`).
