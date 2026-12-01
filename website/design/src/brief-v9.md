# Cala website prototype v9: design brief

Builder spec for v9 of `website/design/index.html` with `i18n/en.json` and `i18n/es.json`. The base is v8 at `33edb65`, app release 1.5.0.

The sources are two code-derived specs in the scratchpad:
- **SB** = `spec-bar.md.out`: bar, preview, switcher and Zones.
- **ST** = `spec-tray.md.out`: More, every tray widget and its panel, themes and settings.

Copy backing comes from `INVENTORY-v8.md` §10 (rows V8-xx) and §4 (proposed EN/ES copy).

Real app captures were not in `scratchpad/refs/` when this brief was written. Section 8 gives the rule for using them.

The owner's verdict on v8 drives the whole brief. The replicas do not look like the app: More uses the old UI, and System and the window preview are different. The tour draws a border that the app never draws. The owner wants a real "wow", and Features rebuilt around four features plus a full Widgets section.

**Governing rule.** Every replica pixel, state, string and timing comes from SB/ST, and through them from `Sources/Cala`. If the app does not do something, the page does not do it either. If a value is unknown, the builder leaves the element out or asks. Nothing is guessed.

---

## 1. Page structure v9

Keep the v7/v8 visual language: navy and mint brand, cold-horizon wallpaper, dark and light page modes, system font, 8 px control radius and 12 px card radius for site chrome. Do not use:
- cream backgrounds
- pill buttons
- 01/02/03 numbering
- purple gradients
- rows of three icon cards
- glassmorphism on site chrome

| # | Section | id | Purpose |
|---|---|---|---|
| 0 | Header | `#top` | Logo and nav: Features · Widgets · Install · FAQ. Language select. The nav gains a "Widgets" link. |
| 1 | Hero | `#intro` | H1, lead, DMG CTA and "See how it works". A full-width **live display** with the real bar at its bottom edge. Holds the wow moment. |
| 2 | Features | `#features` | Four chapters, each a large scene plus a text column, alternating sides: **2.1 Taskbar**, **2.2 Option + Tab**, **2.3 Zones**, **2.4 Tray and More**. |
| 3 | Widgets | `#widgets` | Tray explorer: one exact bar and flyout replica plus a list of all 18 widgets, with benefit and requirement for each. |
| 4 | Themes | `#themes` | Replica of the native theme picker, the transparency slider and the live bar. The chosen theme applies to every replica on the page. |
| 5 | Install | `#install` | As v8. |
| 6 | Permissions | `#permissions` | As v8. |
| 7 | Privacy | `#privacy` | As v8. |
| 8 | FAQ | `#faq` | As v8. |
| 9 | Footer | | As v8. |

The v8 feature cards for quotas, slow Mac, disk, calendar, developer tools and themes are **removed as cards**. Their content moves into Widgets (section 3) or Themes (section 4), and their backed copy keys move with them. Feature IDs change to `feature-taskbar`, `feature-switcher`, `feature-zones` and `feature-tray`. Keep redirects or anchors for the old IDs `feature-thumbnails`, `feature-ai-usage`, `feature-slow-mac`, `feature-disk`, `feature-calendar` and `feature-developer-tools`, pointing to the matching widget in `#widgets` (`#widgets?w=claude-codex` and so on).

### Hero

- **Copy:** keep `heroTitle` + `heroAccent` ("A taskbar / for your Mac." and "Una barra de tareas / para tu Mac.", V8-48), `heroLead` (V8-01), the DMG CTA (V8-44) and `demo.start` (V8-50).
- **Remove the "See how it works" halo pulse.** The page should feel calm. The button stays a standard 8 px radius button.
- **Stage:** an edge-to-edge "display", the full page width with no gutter on the stage itself, about 62–70 vh tall on desktop. It shows the v8 wallpaper and two or three sample windows (Files, Notes, Browser, Terminal; V8-53). The real bar sits on the stage's bottom edge, spans its full width, is one row, 48 high and has square corners (SB "Bar and appearance").
- **Theme:** System by default, following the page's light or dark mode.
- **Bar contents:**
  - Leading: Start, then 4–5 app icons (see the owner decision on icons in section 7).
  - Trailing: More, Wi-Fi, Volume, Claude & Codex, CPU and memory, Disk, Battery, the clock and the 10 px desktop strip.
  - Join appears only while the example meeting is in its window (SB "Join"; V8-11).
- **No entrance animation.** Remove the 0.4 s bar entrance (from +5 px and 0.65 opacity) and the icon stagger. In the app the bar is simply there; the panel "starts shown" (SB "Edge reveal").
- **Remove the theme dots under the bar.** The theme comes from section 4, or from the bar's right-click menu (see the alternative below).

#### Wow moment, recommended: "Peek"

This is exactly what Cala does: SB "Window hover preview" and Preview.swift:143–186,203–223.

1. The visitor points at an app in the hero bar that has **three windows**. Use Browser with three sample windows.
2. After **0.05 s** the preview panel appears above the icon. It appears directly, with no fade:
   - one row of three cards, gap 0
   - radius 18 themed shell
   - 4 px above the bar, centred on the icon and clamped 8 px from the stage edges
3. Moving across the cards, the card under the pointer gets the primary 0.10 / radius 10 hover. **After 40 ms the matching window on the hero desktop comes to the front. 150 ms after leaving the card it goes back.** Sweeping across three cards makes the desktop flip between real windows behind the panel. That is the moment.
4. A click on a card commits: the window stays in front and the panel closes. A click on × closes that sample window and its card disappears.
5. The panel closes 0.30 s after the pointer leaves both the icon and the panel. The bridge extends 6 px horizontally and 14 px vertically.

Thumbnails are the sample windows themselves, scaled down: a live DOM clone or a canvas snapshot, fitted with `object-fit: contain` into W × 0.62 W. They are never separate "artwork".

- **Discoverability:** a single 13 px muted line above the stage's top-left: "Point at an app in the bar" / "Señala una app en la barra". This needs a backing row; see section 7.
- **Touch:** a tap on the icon shows the preview. A tap on a card commits. There is no peek on touch, because there is no hover.

#### Wow moment, alternative: "Snap with Zones from the hero"

1. The visitor drags a hero window by its title bar while holding Shift, or right-clicks during the drag (SB "Drag overlay and snapping").
2. The default "Two columns" layout fades in over **0.12 s**: idle zones black 0.10 with a 1 px label-0.35 stroke.
3. The zone under the pointer turns accent 0.35 with a 3 px accent stroke. It eases in place over 0.12 s.
4. The layout strip pill, "Two columns · Change layout", sits 6 px below the top of the usable area.
5. Hovering the strip expands it into tiles. A **0.35 s dwell ring** switches the layout, the overlay crossfades over 0.15 s and a toast shows the new name for 1.2 s.
6. Dropping snaps the window after a 0.04 s settle.

This is more spectacular, but desktop-pointer only, and the hero headline is about the taskbar. **Recommendation: use Peek in the hero and give Zones the same full interaction in Features 2.3.**

---

## 2. Features: four chapters

### Shared rules

- Each chapter has an H3, a body of one or two lines and a scene. The scene is a "display" crop at **scale 1**, with real app geometry and no CSS zoom on desktop.
- Scenes use the same bar and panel components as the hero. There is no separate "mini bar". SB "Feature mini bars" lists every way the v8 mini bars were wrong.
- **Auto-demo:** when a scene first reaches 45 % visibility, play its real interaction once, at most about 6 s, with the guide pointer (section 4).
  - The demo stops as soon as the visitor's own pointer or keyboard enters the scene. After that the scene is fully live.
  - A small "Replay" / "Repetir" text button sits under the scene. It is site chrome, square-ish, radius 8, no pill.
  - With reduced motion there is no auto-demo. The scene shows its key state, static, with a caption.
- **Remove all v8 scene motion:** the 0.42 s panel fade after 0.24 s, the inset highlights, the 2 px accent underlines and the scene tails or diamonds (SB "Feature preview", "Switcher motion").
- Sample data carries the "Example readings" / "Lecturas de ejemplo" caption (V8-46).

### 2.1 Taskbar (`#feature-taskbar`)

**Headline**
- EN: "A taskbar on every display"
- ES: "Una barra en cada pantalla"
- Backing: V8-113.

**Body**
- EN: "Hover over an app to see up to six window previews. Pin apps, drag them into order, and let the bar hide until you push the pointer against the bottom edge."
- ES: "Pasa el puntero por una app para ver hasta seis vistas previas de sus ventanas. Fija apps, ordénalas arrastrando y deja que la barra se oculte hasta que empujes el puntero contra el borde inferior."
- Backing: V8-56, V8-106, V8-112.

**Scene:** a display crop about 960 × 560 with the bar at the bottom.

**Interactions** (all are app behaviors):
1. **Preview and peek**, exactly as in the hero.
2. **Reorder by dragging an app icon:**
   - The icon lifts after 5 pt of travel, at scale 1.12 with a black 0.35 shadow, blur 8, y +3. It follows x at the bar's mid-height.
   - The other icons reflow with ease-in-out over 0.2 s.
   - On release the icon settles with ease-out over 0.15 s and the ghost is removed after 0.17 s.
   - The cursor is a closed hand while dragging (SB, bar paragraph after the table).
3. **Click the active app with one window to minimise it** (V8-106). The window minimises and its indicator stays. Clicking the minimised preview card restores it; the card shows its cached image at 0.55.
4. **Auto-hide.** A small switch under the scene, "Hide bar automatically" / "Ocultar barra automáticamente", which is the app's own menu string (BarModule.swift:917).
   - Turning it on slides the bar out of the scene's bottom edge over 0.18 s. Only the whole panel moves: no fade, no per-icon motion.
   - Pointer dwell of 0.25 s in the bottom 2 px band, or a 0.10 s downward push, brings it back. It hides again 0.50 s after the pointer leaves, or 0.12 s if it was just revealed and not used (SB "Edge reveal").
5. **Running state:**
   - Front app: tile 0.14 and a 16 × 2.5 accent capsule.
   - Other running apps with windows: a 6 × 2.5 secondary capsule.
   - A running app without windows: a 4 × 4 secondary dot at 0.70.
   - A closed pinned app has no indicator.

**Auto-demo, about 5 s:** the pointer moves onto Browser, the preview appears, the pointer sweeps two cards and the desktop peeks. Then it drags Notes ahead of Files.

**Premium feel:** truthful immediacy, meaning the panel appears in 50 ms with no fade, the 40 / 150 ms peek, and the 1.12 lift with its 0.2 s reflow. There is no easing on hover fills, because the app has no hover animation (SB "Hover flags…").

**Mobile, 375 px:**
- The scene is 343 px wide at scale 1. The bar spans it with Start, three apps, Wi-Fi, Battery and the clock. The rest is assigned to More, which is a real configuration (V8-105).
- The preview uses the app's own width formula against the scene width: W = min(420, (343 − 16)/n − 16). With n = 2, W = 147.
- Tap opens the preview. Peek is replaced by tapping a card. The reorder demo is a long-press drag; if that is not feasible, play it as the auto-demo only.

### 2.2 Option + Tab (`#feature-switcher`)

**Headline**
- EN: "Switch windows with Option + Tab"
- ES: "Cambia de ventana con Opción + Tab"
- Backing: V8-51 (`switcherTitle`).

**Body**
- EN: "See your open windows as cards, up to 20, minimized ones included. Keep Option held, press / and type part of a name, then release Option to switch."
- ES: "Ve tus ventanas como tarjetas, hasta 20, también las minimizadas. Mantén Opción, pulsa / y escribe parte del nombre; suelta Opción para cambiar."
- Backing: V8-04, V8-103, `lower.switcherCopy`.

**Scene:** a display crop about 960 × 600. The switcher panel is **centred in the display** (SB "Option-Tab window switcher"):
- radius 18 themed shell
- padding 14, plus 34 extra at the bottom for the footer
- grid gap 8
- grid built with the app's column-fitting algorithm (SB first bullet under the switcher)

**Cards:**
- 18 × 18 icon and a 12 medium title with gap 6, above a thumbnail W × 0.625 W with radius 7 and black 0.12 behind it. The thumbnail has no stroke.
- The card radius is 11. Unselected cards are clear.
- The selected card has an accent 0.25 fill and a 2.5 px accent stroke.

**Footer:** painted text, no field, centred, one line:
- EN: "W close · Q quit app · M minimize/restore · type to search"
- ES: "W cerrar · Q salir de la app · M minimizar/restaurar · escribe para buscar"
- 11 px at 0.60 opacity. While searching it shows the magnifier at 11 and the query at 12 medium, or "Type to search…". "No matches" sits inline at 11 / 0.60. Strings come from Switcher.swift:103–118.

**Interaction**, with the scene focused or hovered:

| Input | Effect |
|---|---|
| Option + Tab | Opens the panel with index 1 selected, or index 0 if there is one window. |
| Tab / Shift + Tab, arrows | Cycle the selection. |
| Releasing Option or Enter | Commits: the scene's desktop brings that window forward. |
| Escape | Clears the search first; a second Escape cancels. |
| / | Starts text search. |
| Letters, digits and space other than W, Q and M | Start the search directly. |
| W | Closes the selected sample window. |
| Q | Quits the sample app: its cards go and the bar indicator goes. |
| M | Toggles minimise; the card dims to 0.55 in place. |
| Typing | Filters by case-insensitive substring of app name or title. The panel resizes and recentres with no animation. |

- **Touch and no-keyboard:** a site button under the scene, "Try Option + Tab" / "Prueba Opción + Tab", opens the panel. Tapping a card commits. A second site button, "Search" / "Buscar", sets search mode and focuses a visually hidden input that feeds the painted footer. Nothing inside the replica looks like a field.
- **Remove from v8:** the top search field, the keycap heading, the Search button inside the panel, the bordered cards, and the bottom-anchored placement (SB "Switcher container/grid", "Switcher search and input").
- **Auto-demo:** the panel opens and selection steps to card 2. "/" then "no" filter the grid to Notes. Release commits.
- **Premium feel:** zero-latency selection paint and live reflow on every keystroke, as in the app.
- **Mobile:** the panel is computed by the same algorithm against the scene size (343 × 520), which typically gives two columns. Footer text truncates with a tail ellipsis as in the app (`lineLimit(1)`).

### 2.3 Zones (`#feature-zones`)

**Headline**
- EN: "Snap windows into Zones"
- ES: "Encaja ventanas en Zonas"
- Backing: V8-101 (`zonesTitle`).

**Body**
- EN: "Pick halves, thirds or your own layout for each display. Drag a window, hold Shift or right-click, and drop it on a zone."
- ES: "Elige mitades, tercios o tu propia distribución para cada pantalla. Arrastra una ventana, mantén Mayús o haz clic derecho y suéltala sobre una zona."
- Backing: V8-101, a condensation of its §4 copy.
- An optional third line in a disclosure, V8-117: "Draw zones freely or split and merge tiles. Hold Command to fit a window across neighboring zones."

**Scene:** a display crop about 960 × 600 with a menu-bar strip on top. The usable rect excludes the menu bar and the bar (SB "Panel per display…"). It holds two sample windows.

**Overlay** (SB "Drag overlay"):
- Gap 8 between zones. Each rect is inset 1.5 with radius min(10, …).
- Idle zones: fill black 0.10 with a **solid** 1 px stroke in the label colour at 0.35. **Not dashed.**
- Target zone: accent 0.35 fill and a 3 px accent stroke, painted last.
- With Command spanning: the soft members get accent 0.12 and one strong target encloses them.
- There are no labels, no thumbnails and no full-screen scrim.

**Strip** (SB "Layout strip picker"):
- Collapsed: a 28 px high pill showing a 26 × 16 mini picture, the name in 12 semibold, " · Change layout" / " · Cambiar distribución" in 12 regular secondary, and an accent chevron. Background is the window colour at 0.82, with a 1 px separator stroke and a black 0.25 shadow, blur 10, y +2.
- Expanded: 88 × 74 tiles with the selected tile ringed and a hover fill of accent 0.14.
- Dwell ring: radius 7, 2.5 px accent arc, 0.35 s to switch.
- Toast: 30 px high, HUD-material approximation, 13 semibold, shown for 1.2 s.

**Layout names** in the strip are the real built-ins (ZoneTemplates.swift:10–18):

| EN | ES |
|---|---|
| Two columns | Dos columnas |
| Three columns | Tres columnas |
| 2 × 2 grid | Cuadrícula 2 × 2 |
| Main + side | Principal + lateral |
| Side + main | Lateral + principal |
| Two rows | Dos filas |
| Main + two stacked | Principal + dos apiladas |
| Wide center | Centro ancho |

**Interaction**, desktop pointer:
1. Drag a window title bar. Holding Shift or right-clicking during the drag toggles Zones mode.
2. The overlay fades in over 0.12 s. The target follows the pointer.
3. Release over a zone snaps the window to the gapped rect after 0.04 s. Release outside leaves the window where it is. Release on the expanded strip does not snap.
4. Command + move spans neighbouring compatible zones.

**Touch / mobile:** a three-step stepper below the scene, using site buttons "Show zones", "Pick a zone" and "Drop", over a static scene that shows each real state. No gesture is simulated on the visitor's finger. V8-101 §4 asks for steps or an image on mobile.

**Auto-demo:** the pointer drags Files and Shift appears as a small keycap caption **outside** the replica. The overlay shows, the target moves from left to right, and the window drops and snaps. Then the pointer hovers the strip, the ring fills, and "Three columns" plus the toast appear.

**Premium feel:** the 0.12 s overlay fade, the target path interpolating in place, the 0.15 s crossfade between layouts and the dwell ring progress. All are app values.

**Do not show the Zones editor** in v9. It would overload the scene. V8-117's line covers the claim. If the owner wants the editor, it is a separate replica from SB "Zones editor" and needs a capture first.

Note: Zones is off by default and is chosen at setup (Config.swift:35; V8-102). Do not write "on by default". The words "By default" in V8-101 refer to the activation gesture only.

### 2.4 Tray and More (`#feature-tray`)

**Headline**
- EN: "Make the tray your own"
- ES: "Organiza tu bandeja"
- Backing: `trayTitle`, V8-57, V8-105.

**Body**
- EN: "Keep what you use in the bar and move the rest into More. Drag to reorder; items in More stay active."
- ES: "Deja en la barra lo que usas y mueve el resto a Más. Arrastra para ordenar; los elementos de Más siguen activos."
- Backing: V8-105.

**Scene:** a crop of the trailing third of the bar, about 640 × 420, with the **current More panel** open above the chevron (ST "More panel"):
- Header "More" / "Más" in 14 semibold.
- A grid of **42 px slots × 48 px rows**, 6 columns, intrinsic width 288. The faces are the same live faces as in the bar, with **no captions, no card borders and no tile backgrounds.**
- The default items are Keyboard ("US" at 11 regular), Bluetooth, Brightness, User, Downloads and Trash.
- Then a divider and a Row with `slider.horizontal.3` and "Choose what to show…" / "Elegir qué se muestra…" (Overflow.swift:130).
- The shell is 18 padding, radius 18 and opaque.

**Interaction:**
- **Drag a face inside the grid:** 3 pt threshold, lift 1.08 with a black 0.18 shadow, blur 6, y 2. Peers reflow with ease-out over 0.12 s. Only the lifted cell keeps its highlight. There is no insertion line and no ghost.
- **Right-click a face** opens a pointer-anchored native-style menu: "Move to bar / Mover a la barra", "Hide / Ocultar", a separator, then "Tray settings… / Configurar bandeja…".
  - "Move to bar" appends the item to the bar's tray. On the bar the menu reads "Move to More / Mover a Más".
  - The panel stays open when the menu is dismissed and closes if the grid becomes empty (V8-121).
- **Keyboard alternative:** this replaces v8's select plus earlier/later buttons. Focus a face (roving tabindex in the grid) and press Shift + F10 or the context-menu key to open the same menu. Option + ← / → moves the item. This is a site keyboard affordance with no visual change to the replica. The replica must not gain any buttons.
- **Remove from v8:** the three-column bordered tiles, visible labels, Sound in More, "Profiles" text, the inline help, the pending-capture note, the select with earlier/later buttons, the inline context group and the accent selected tile (ST "More panel", Web → app).

**Auto-demo:** the chevron opens More, Downloads is dragged one slot left with the lift, then a right-click and "Move to bar" puts Downloads into the bar tray.

**Link out:** under the scene, "See every widget →" / "Ver todos los widgets →" goes to `#widgets`.

**Mobile:** More (288 wide) fits at scale 1. The context menu opens with a long-press, which is a site affordance.

---

## 3. Widgets section (`#widgets`)

**Title**
- EN: "Widgets for your tray"
- ES: "Widgets para tu bandeja"

The naming needs an owner decision; see section 7.

**Intro**
- EN: "Each one opens its own panel from the bar. Show the ones you want in the bar, keep others in More, or hide them in Settings → Tray."
- ES: "Cada uno abre su propio panel desde la barra. Muestra en la barra los que quieras, deja otros en Más u ocúltalos en Configuración → Bandeja."
- Backing: V8-105, V8-57 (`trayConfig`).

### 3.1 Full inventory, from code

The inventory comes from ST "Inventory boundaries" and the top table. There is **no Weather, no Ethernet and no standalone Energy item**. Energy is a tab inside System. The update button is not a widget.

| # | Widget EN / ES (ST name) | Default place | One-line benefit EN / ES | Requirement EN / ES | Backing |
|---|---|---|---|---|---|
| 1 | Wi-Fi / Wi-Fi | Bar | See your connection and switch networks. / Consulta tu conexión y cambia de red. | Location permission to show network names. / Permiso de Ubicación para ver los nombres de red. | V8-54 (labels, permission); **NEW ROW** for "switch networks" (Flyout.swift:162–199) |
| 2 | Volume / Volumen (panel "Sound / Sonido") | Bar | Change or mute the sound. Scroll over the icon to adjust it. / Cambia o silencia el sonido. Desplázate sobre el icono para ajustarlo. | None. / Ninguno. | V8-54 (`sound`); **NEW ROW** for mute and scroll (Flyout.swift:203–214; BarModule.swift:340–344) |
| 3 | Claude & Codex / Claude y Codex (panel "AI plan usage / Uso de planes de IA") | Bar | See how much of your plan is left and when it resets. / Consulta cuánto te queda del plan y cuándo se renueva. | Signed in to Claude or Codex on this Mac. Notifications for alerts. / Sesión iniciada en Claude o Codex en este Mac. Notificaciones para los avisos. | V8-05, V8-59, V8-10, V8-35 |
| 4 | CPU and memory / CPU y memoria (panel "System / Sistema") | Bar | See which apps use the most processor, memory and energy, and when a restart could help. / Descubre qué apps usan más procesador, memoria y energía, y cuándo conviene reiniciar. | None. / Ninguno. | V8-08, V8-60, V8-114 |
| 5 | Disk / Disco (panel "Storage / Almacenamiento") | Bar | See what fills your disk and free up space. / Descubre qué llena tu disco y libera espacio. | macOS may ask for folder access while measuring. / macOS puede pedir acceso a carpetas al medir. | V8-61, V8-09, V8-118 |
| 6 | Docker / Docker | Bar, if detected | Start, stop and restart containers. / Inicia, detén y reinicia contenedores. | A compatible local Docker installation. / Una instalación local compatible de Docker. | V8-109 |
| 7 | Local servers / Servidores locales | Bar | See dev servers and databases with their ports, then open or stop them. / Consulta servidores de desarrollo y bases de datos con sus puertos, y ábrelos o detenlos. | None. / Ninguno. | V8-108 |
| 8 | Projects / Proyectos | Bar, once available | See review requests, failed checks and deployments that need you. / Consulta revisiones, comprobaciones fallidas y despliegues que requieren tu atención. | GitHub CLI signed in (`gh auth login`). Optional Vercel and Sentry tokens. / GitHub CLI con sesión iniciada (`gh auth login`). Tokens opcionales de Vercel y Sentry. | V8-119, V8-120 |
| 9 | Mail / Correo | Bar, once configured | Read unread mail, archive it or move it to Trash. / Lee el correo sin leer, archívalo o muévelo a la Papelera. | Gmail, iCloud Mail or Yahoo Mail with an app password. / Gmail, iCloud Mail o Yahoo Mail con contraseña de aplicación. | V8-110, V8-107 |
| 10 | Tasks / Tareas | Bar, once connected | See tasks due today or overdue, and add, edit and complete them. / Consulta tareas que vencen hoy o vencidas, y añádelas, edítalas y complétalas. | A Google account, if Google Tasks is available for it. / Una cuenta de Google, si Google Tasks está disponible para ella. | V8-111 (keep its conditional wording) |
| 11 | Battery / Batería | Bar, on Macs with a battery | See charge and time left, and turn on Low Power Mode. / Consulta la carga y el tiempo restante, y activa el modo de bajo consumo. | Low Power Mode may ask for your password. / El modo de bajo consumo puede pedir tu contraseña. | V8-54 |
| 12 | Keyboard / Teclado | More | Switch keyboard language. / Cambia el idioma del teclado. | None. / Ninguno. | V8-81 |
| 13 | Bluetooth / Bluetooth | More | Turn Bluetooth on or off and connect paired devices. / Activa o desactiva Bluetooth y conecta dispositivos enlazados. | Bluetooth permission for the device list. / Permiso de Bluetooth para la lista de dispositivos. | V8-54; **NEW ROW** for "connect" (Flyout.swift:217–240) |
| 14 | Brightness / Brillo | More, if supported | Adjust display brightness. / Ajusta el brillo de la pantalla. | A display with brightness control. / Una pantalla con control de brillo. | V8-54 |
| 15 | User / Usuario (panel "Profiles / Perfiles") | More | Switch to another user or the login window. / Cambia a otro usuario o a la ventana de inicio de sesión. | None. / Ninguno. | V8-54 (`profiles`, `loginWindow`); **NEW ROW** for "switch" (Flyout.swift:257–280) |
| 16 | Downloads / Descargas | More | Open recent downloads or show them in Finder. / Abre las descargas recientes o muéstralas en Finder. | macOS may ask for access to Downloads. / macOS puede pedir acceso a Descargas. | V8-58, V8-118; **NEW ROW** for "show in Finder" (Overflow.swift:146–244) |
| 17 | Trash / Papelera | More | See how many items are in the Trash, and open or empty it. / Consulta cuántos elementos hay en la Papelera, ábrela o vacíala. | Finder automation to count and empty. / Automatización de Finder para contar y vaciar. | V8-58, V8-09 |
| 18 | Clock and Calendar / Reloj y Calendario | Always | See the month and your upcoming events. / Consulta el mes y tus próximos eventos. | Calendar access for events. / Acceso a Calendario para los eventos. | V8-62, V8-115, V8-79 |
| (19) | Join / Unirse | Appears before a call | Join your next video call from the bar. / Únete a tu próxima videollamada desde la barra. | Calendar access and a supported meeting link. / Acceso a Calendario y un enlace de reunión compatible. | V8-11, V8-27 |

More itself is the container, not a list entry; Feature 2.4 covers it.

### 3.2 Presentation: "Tray explorer"

This is a master–detail layout. It is not a card grid.

**Desktop, 1100 px and wider.** A two-column band, 8 : 4.

**Left column: the stage.**
- About 760 × 600: wallpaper, the real bar at the bottom spanning the stage width, and **every bar-default widget** with example readings, in native order (ST "In-bar tray faces" / SB "In-bar tray faces"): `[Join] [^] Wi-Fi Volume Claude&Codex CPU/mem Disk Docker Servers Projects Mail Tasks Battery | clock | desktop strip`.
- No apps are needed on the left, apart from Start and two icons for context.
- The selected widget's **exact flyout** is open above its face: centred on the trigger, its bottom 6 px above the bar and clamped 8 px from the stage sides. Widths are 316 for small panes, 380 for Clock, Disk, Docker, Servers, Projects, Mail, Tasks and Claude & Codex, and 420 for System. The height budget is max(300, stage height − 90) (ST "Shared bar and flyout geometry").
- **Default selection on load:** CPU and memory (System). It is the most universally useful panel and the one the owner flagged.

**Right column: the list.** Three groups, each with a 12 px muted group label:
- "In the bar" / "En la barra": items 1–11.
- "In More" / "En Más": items 12–17.
- "Always there" / "Siempre presentes": items 18–19.

Each row is a 36 px button with an 18 px monochrome glyph matching the face's SF Symbol silhouette, and the name in 14 / 600 site type. The **selected** row expands in place, with no animation beyond a 120 ms height ease, to show:
- the one-line benefit, 14 / 1.45, muted text colour
- a requirement line in 12.5 px, with a small info glyph and "Needs:" / "Necesita:" before the requirement text, or "Works out of the box" / "Funciona sin configurar" when there is none

The selected row gets a 2 px mint bar on its leading edge. That is site UI, never inside the replica.

**Interaction**

Clicking a face in the replica behaves **exactly like the app**:
- It opens that flyout and closes the previous one directly, with no fade or slide (ST "Flyout shell").
- Clicking the same face again closes it.
- Escape or a click outside the stage closes it.
- The face shows the shared tray hover only while hovered. There is no persistent selected state on the face.

Clicking the More chevron opens the More panel. Clicking a face inside More navigates the same shell to that pane, with the leading "‹ More" / "‹ Más" in 11.5 medium secondary.

The list and the stage stay in sync. Selecting a More item from the list opens More first, then the pane, so the back affordance shows.

Panel contents are fully exact, static-data replicas:

| Panel | Replica spec |
|---|---|
| System | ST "System, Energy and System Details": three meter rows, 130 px sparklines, segmented picker, consumer list with share bars, footer. "Details ›" navigates to the System Details screen, also in ST. |
| Claude & Codex | ST "Claude & Codex" |
| Disk | ST "Disk" |
| Calendar | ST "Calendar, clock and Join" |
| Wi-Fi, Bluetooth, Brightness, Volume, Battery, User, Downloads, Trash, Keyboard | Each panel's own ST section |
| Local servers | ST "Local servers" |
| Docker | ST "Docker" |
| Projects | ST "Projects", the Activity view |
| Mail | ST "Mail", the inbox only. Opening the reader is optional, phase C. |
| Tasks | ST "Tasks" |

Inside panels:
- Toggles, sliders and segmented controls work on sample state. Toggle ease-out over 0.12 s, slider live.
- Rows show the primary 0.09 hover at radius 7.
- Actions that would leave the app, such as "Open Calendar" or "Activity Monitor", do nothing beyond their hover state. A click on them fires a polite live-region note: "In Cala this opens Activity Monitor." That is site UI.

**Keyboard**
- The list is `role="tablist"` with vertical orientation and each row is `role="tab"`. The stage is the `tabpanel`.
- ↑ / ↓ / Home / End move and select. Enter or Space also selects.
- Tab from the list moves into the tabpanel's operable controls: toggles, segmented controls and the back chevron.
- Escape inside the panel returns focus to the list.
- Replica bar faces are pointer targets with `tabindex="-1"`. The list is their keyboard equivalent.
- The replica content gets `aria-hidden="true"` except for operable controls. A visually hidden summary carries the benefit and requirement, so screen readers get the same information without the sample numbers.

**768–1099 px.** The stage goes full width on top and the list goes below it in two columns. The selected item's benefit and requirement appear in a caption block directly under the stage.

**375 px**
- The stage is 375 wide edge to edge and about 600 tall.
- The bar uses a **realistic narrow configuration**: More, Wi-Fi, CPU and memory, Battery and the clock in the bar, with every other widget in More (V8-105). This is a real user configuration, not a hack.
- Flyouts are rendered at native size and **uniformly scaled** to fit the 375 − 16 = 359 px width, with a minimum scale of 0.82 for the 420-wide System panel. Smaller panels stay at 1. They keep the 8 px clamp.
- The list becomes a single column under the stage. Only the selected row is expanded. The caption is announced in an `aria-live="polite"` region.
- Selecting a widget scrolls the stage into view only if less than 50 % of it is visible.

**Premium feel**
- Instant open with no animation, as in the app.
- The System skeleton pulse on first open: alpha 0.88 + 0.12·cos(t·π/1.3) for 600 ms, then data. **Only if the owner agrees that showing the loading state is welcome.** Otherwise show data directly.
- Live clock in the bar, updating every 1 s.
- The Join pill appearing when the example meeting enters its 5-minute window.

### 3.3 Build phasing

| Phase | Scope |
|---|---|
| **A, must** | System (and System Details), Claude & Codex, Disk, Calendar + Join, More, Wi-Fi, Volume, Battery |
| **B** | Local servers, Docker, Projects, Mail inbox, Tasks |
| **C** | Keyboard, Bluetooth, Brightness, User, Downloads, Trash. These share the Row/Header/Toggle/Slider primitives (ST "Shared Row/Header/Toggle"), so they are quick once A is done. Mail reader and System Restart subpage are optional. |

---

## 4. Tour: "See how it works"

### Remove

- **The `.tour-target` inset accent box-shadow**, `index.html:789` and `pointTourAt` at `:3615–3625`. This is the fake border the owner saw. Delete the class and every call that adds it.
- The other v8 scene highlights: the inset accent underline of the feature mini bars and the scheduled 2 px inset highlight in the thumbnail scene (SB "Feature mini bars"; ST "Window preview…").
- The `data-front` 1 px outline around the front app icon (SB "App hover, open preview and front").
- The persistent `aria-expanded` hover fill on bar items. Hover is shown only under the pointer (real or guide).
- The cursor click pulse, scale 0.78 over 230 ms. The macOS pointer does not animate on click. The click is shown by the app's own response.
- These steps, because they demonstrate macOS rather than Cala: **focus** ("Click a window to bring it to the front"), **maximize** and **restore** (the green traffic-light button).
- The CTA halo pulse.

### Keep, rebuilt on the real replicas

About 11 steps, 2.3 s reading each, as in v8:

| # | Step | What happens | Backing |
|---|---|---|---|
| 1 | preview | Pointer onto Browser. The preview appears after 50 ms. | V8-56 |
| 2 | peek | Pointer slides across the cards and the windows peek. | **NEW ROW** |
| 3 | minimize | Click the active app with one window; it minimises. | V8-106, `demo.tour-minimize` |
| 4 | reopen | Pointer on the icon, then click the dimmed 0.55 card; the window returns. | V8-74 |
| 5 | pin / reorder | Drag Notes ahead of Files with the 1.12 lift and 0.2 s reflow, instead of v8's instant DOM move. | V8-106 |
| 6 | autohide | The bar slides out over 0.18 s, the pointer pushes the bottom edge and the bar returns. | V8-112 |
| 7 | switcher | Option + Tab, then "/no", then release. | V8-103 |
| 8 | zones | Drag Files with Shift, see the target, drop and snap. | V8-101 |
| 9 | widgets | Open CPU and memory, then Claude & Codex. | V8-60, V8-59 |
| 10 | calendar + join | Clock flyout, then the Join pill. | V8-62, V8-11 |
| 11 | theme | Right-click the empty bar, then the native-style menu, then Theme › Sunset. | **NEW ROW** (BarModule.swift:915–934) |

Step 11 can fall back to v8's `demo.tour-theme` via the Themes picker if the new row is refused.

### Pointer

The guide pointer is a drawn **macOS arrow** at the standard default size. Take the exact silhouette and size from a reference capture once it exists; until then use a plain black arrow with a white 1 px outline at about 18 × 24 px, and no 26 px icon-sprite cursor.

Pointer type follows the app (SB, bar reorder paragraph):

| Where | Pointer |
|---|---|
| Over bar targets: app tiles, tray faces, Start | Pointing hand |
| Empty bar and desktop | Arrow |
| Dragging an icon | Closed hand |
| Dragging a window | Arrow |

- **Movement:** keep the 0.55 s `cubic-bezier(.25,.8,.32,1)` travel. Movement is the visitor's hand, not app UI, so a natural ease is allowed.
- **Hover on arrival:** the target shows **only the app's own hover**. App tile: primary 0.08, or 0.14 when front. Tray face: radius 6, inset 3, white 0.14 plus a 0.5 px white 0.10 stroke in dark, black 0.08 in light. No ring and no outline.
- Keyboard focus rings remain for real keyboard users and are never triggered by the tour.

### Controls

Keep Pause / Resume, Close, Escape, Tab-out cancel and the restore-state snapshot (v8 code). With reduced motion there is no pointer: Next advances and each step jumps to its end state.

---

## 5. Themes (`#themes`)

### Exact list

Source: Theme.swift:13–33; ST "Themes" table; SB "Theme tokens".

| ID | EN / ES | Bar (leading → trailing) | Accent | Appearance |
|---|---|---|---|---|
| system | System / Sistema | macOS `regularMaterial`, following light or dark | OS accent | follows macOS |
| graphite | Graphite / Grafito | #2B2D31 → #1E1F22 | #5B9DFF | dark |
| midnight | Midnight / Medianoche | #141B3A → #0B1026 | #7C9CFF | dark |
| ocean | Ocean / Océano | #0E7490 → #1D4ED8 | #7DF9FF | dark |
| sunset | Sunset / Atardecer | #F97316 → #DB2777 | #FFF1B8 | dark |
| forest | Forest / Bosque | #14532D → #365314 | #A3E635 | dark |
| lavender | Lavender / Lavanda | #7C3AED → #C026D3 | #F5D0FE | dark |
| candy | Candy / Chicle | #FBCFE8 → #BAE6FD | #DB2777 | light |
| snow | Snow / Nieve | #F8FAFC → #E2E8F0 | #2563EB | light |

The names and stops in v8 already match. **Fix the paint, not the list.**

**Bar paint**
- Named themes: `linear-gradient(to right, stop1, stop2)` with **no backdrop blur and no extra wash**. Delete the Ocean `#071A2C24`, Sunset `#29122679` / `#29122669` and Lavender `#21123829` layers and the Sunset mask.
- System: a translucent neutral `backdrop-filter: blur() saturate()` over the wallpaper. Tune it against a capture; it must not be the v8 navy `#142033EB → #1C2A3BEB`. The accent is a stand-in for the macOS default blue, #0A84FF in dark and #007AFF in light.
- All themes: one 0.5 px top hairline in primary at 0.12. No mint top border and no upward shadows.
- Ink is semantic primary or secondary for the theme's appearance. Start uses the exact theme accent.
- Bar opacity applies to the background only, from 1 down to 0.2. Icons and text stay opaque (V8-55).

**Panels** (shell, preview and switcher)
- Opaque base #25272D in dark, #FFFFFF in light.
- For named themes only, a diagonal wash of the theme's two stops at alpha 0.08, from top-left to bottom-right. Radius 18, a 0.5 px inset line (white 0.10 dark, black 0.08 light) and shadow `0 4px 12px rgba(0,0,0,.24 / .12)`.
- Cards #2D3037 / #F4F5F7.
- Control blue #0A84FF / #007AFF.
- Status colours: OK #65D5AA / #147D59, attention #FFB340 / #C77700, critical #FF6961 / #D70015.

### Picker: replica of the app's own theme popover

Source: Settings/GeneralSettings.swift:83–159; ST "Settings that change appearance".

- **Shell:** popover 350 wide, padding 16, three-column grid with gaps of 12 horizontal and 14 vertical.
- **Tile:** 58 high, radius 10, filled with the theme gradient and stroked in primary 0.12 at 0.5 px. The System tile preview is #F1F3F6 → #3A3D44.
- **Bottom motif:** an accent dot 7 × 7 plus white bars 14 × 4 at 0.55 and 10 × 4 at 0.35, gap 4, inset 9 from the bottom.
- **Label:** below the tile, 11.5, gap 7. Semibold when selected.
- **Selected:** a 16 px check with padding 5, and an outer ring radius 13, stroke 2.5, inset 3.
- **Hover:** scale 1.03 with ease-out over 0.12 s. The check appears with a spring (response 0.28, damping 0.75); the CSS approximation is `cubic-bezier(.34,1.4,.64,1)` at about 280 ms.

**Section layout**
- Desktop: the popover replica on the left with an inline arrow pointing to a "Cala theme" row. On the right, the live bar (full) over the wallpaper with a preview flyout open (CPU and memory) so the 0.08 tint is visible.
- Under the bar sits a replica of the app's **Transparency slider**: 0–80 % in 2 % steps, track 4 px radius 2, blue fill, white knob (ST "Toggle… SliderRow" and "Style range").
- **Choosing a tile applies the theme immediately** to the bar and to every replica on the page: hero, features, widgets. There is no crossfade, because the live bar has none (SB "Live bar has no explicit theme crossfade"). There is no wallpaper change; remove v8's 0.42 s wallpaper and 0.36 s bar crossfades.
- Persist the choice in `localStorage` (`cala-website-theme`) as a viewer convenience.

**Keyboard:** the popover tiles are `role="radiogroup"` with arrow keys moving through the three-column grid.

**Mobile:** the popover replica at 350 wide is scaled to fit 343 (0.98). The bar is below it.

**Copy**
- H2: "Nine themes for your bar" / "Nueve temas para tu barra" (V8-55)
- Body: `lower.themeCopy` (V8-55)

---

## 6. Fidelity rules for the builder

1. **Values only from SB/ST**, which cite Swift `file:line`. One logical point is one CSS px at scale 1. Keep fractional strokes (0.5, 1.5, 2.5) with inset box-shadow or SVG.
2. **Font:** `-apple-system, BlinkMacSystemFont, system-ui, sans-serif`, with `line-height: normal` inside replicas.
   - Weights: regular, medium, semibold and bold map to 400, 500, 600 and 700. Light is 300 (the clock's 28 light).
   - Use `font-variant-numeric: tabular-nums` wherever the source has `.monospacedDigit()`: bar readings 9.5 medium, meters, quota percent.
   - **No monospace** in the bar clock or readings. Remove `ui-monospace` from the clock.
3. **Symbols:** match SF Symbols silhouettes at the stated point size, usually 14 in the tray, 18 for Start and 13 for `server.rack`.
   - Redraw `icons.svg` entries to SF proportions: filled where the symbol is filled (`speaker.wave.N.fill`, `square.grid.2x2.fill`), with stroke weights matching SF Regular. Do not use the generic 1.65 px stroke at 1.15 em.
   - Custom marks use their source paths: the Claude spark, the Codex cloud with a 1.35 stroke, the Bluetooth shape with a 1.5 stroke, and the Docker whale at 18 × 14.
4. **Materials:**
   - Only the System bar and the Zones toast (HUD) are translucent. Use `backdrop-filter` there.
   - Flyouts, preview, switcher and the theme popover body are **opaque**.
   - Named-theme bars have no blur.
5. **No invented states.** Delete all of the following:
   - hover outlines
   - persistent "open" fills on bar items
   - accent underlines
   - minimised text badges
   - the web tooltip box on bar items. Native `.help` timing and shape are OS-controlled, so omit the tooltip and keep accessible names until a capture shows it.
   - entrance staggers and scroll-reveal fades on replicas
   - tails or diamonds on panels
   - a "below the bar" placement for previews
6. **No invented motion.** Use only the app's timings:

| Element | Timing |
|---|---|
| Bar hide / show | 0.18 s. Approximate the AppKit curve with `ease-in-out`. |
| Reorder | Ease-in-out 0.2 s. Lift 1.12 with a black 0.35 shadow, blur 8, y 3. Settle ease-out 0.15 s. |
| More drag | Lift 1.08, peers ease-out 0.12 s. |
| Preview | Appears after 0.05 s and closes 0.30 s after the pointer leaves, with no fade. Peek after 40 ms, restore after 150 ms. |
| Zones | Overlay 0.12 s, target 0.12 s ease-out, layout swap 0.15 s, dwell 0.35 s, toast 1.2 s. |
| Toggles | 0.12 s ease-out. |
| Attention hop | −5 px, 0.24 s per phase. |
| Launch | Ghost scales 1 → 2.6 while alpha goes 0.55 → 0 over 0.45 s ease-out. The icon breathes between 1 and 0.86 scale and between 1 and 0.55 alpha, 0.45 s per phase. |

   Reduced motion removes launch, ghost and bounce. The attention state becomes the accent 0.16 fill plus a 1.5 px accent ring, which is the app's own Reduce Motion state.
7. **Layout math is the app's.** Compute the preview card width W, the switcher columns and the More width with the source formulas against the scene's logical screen size. Do not hard-code CSS grids.
8. **App UI strings are verbatim** from the `tx("EN","ES")` calls in Sources, such as Switcher.swift:111 and Overflow.swift:130. Never paraphrase strings inside a replica. Website copy outside replicas uses i18n keys backed by V8 rows.
9. **Sample data is labelled.** The "Example readings" caption (V8-46) goes under every scene that shows numbers. Numbers must obey the app rules:
   - quota: green at 25 % or more, attention under 25 %, critical under 10 %
   - disk: attention under 20 %, critical under 10 %
   - System heat beats memory beats CPU
   - Energy impact is a score with no unit (V8-60)
10. **One component set.** Hero, features, widgets and themes all mount the same `Bar`, `TrayFace`, `Flyout(shell)`, `Row`, `Header`, `Toggle`, `Slider`, `PreviewPanel`, `Switcher` and `ZonesOverlay` components. The v8 split into hero and "mini" variants is removed.
11. **Light and dark.** Replicas follow the page scheme for the System theme. Named themes force their own appearance (Candy and Snow light, the rest dark) inside the bar. Panels use the scheme the theme implies.
12. **Captures win.** Once `scratchpad/refs/` has real captures, compare each replica at 1× and 2× in the same theme and wallpaper. If a capture contradicts SB/ST, report it to the owner before changing anything. If the capture shows an OS-controlled value that the specs leave open (material tint, tooltip, menu chrome, pointer), take it from the capture.

### Top 20 mismatches to fix first

The format is web value → app value, with the spec section.

1. **Tour hover border:** `.tour-target` 2 px inset accent ring → no border; the target shows only the native hover fill. SB "App hover…", ST "Window preview and the 'See how it works' bar state".
2. **More panel:** three bordered, labelled tiles with select and earlier/later buttons → 42 px × 48 px slot grid of live faces with no labels, a header, a divider and the "Choose what to show…" Row; lift drag and a native context menu. ST "More panel".
3. **System panel:** three text chips plus a capture placeholder → three meter rows (Processor, Memory, Energy) with a status dot, a 20 semibold value and a 130 px sparkline; a segmented picker, the consumers list with share bars, and the Activity Monitor / Details footer. ST "System…".
4. **System bar face:** a fixed CPU glyph with no value → one metric glyph (`cpu`, `memorychip` or `thermometer.medium`) over a 9.5 medium percent, status-inked, with a restart dot when advised. SB "System".
5. **Window preview structure:** one tall card, 194 px, pad 7, bordered tile, 12 px title, no close → one horizontal row of up to six cards with gap 0. Each card is W + 16 with a 28 px header (20 px icon, 14 medium title, 28 × 28 close with a 12 semibold xmark) and a W × 0.62 W thumbnail (radius 8, black 0.12 behind, 0.5 px primary 0.10 stroke). Card hover is primary 0.10 at radius 10. No minimised tag. SB "Window hover preview".
6. **Preview timing and placement:** immediate open, 190 ms fade, 160 ms grace, 76 px offset, may open below → 0.05 s dwell, no fade, 0.30 s grace with a 6 / 14 px bridge, 4 px above the bar, clamped 8 px, never below. Add peek at 40 ms / 150 ms. SB "Hero preview placement / time".
7. **Bar size:** 66 px desktop / 99 px mobile, wrapped rows, outer gutter → 48 px, one row, full stage width, 8 px leading inset only when left-aligned. SB "Hero bar dimensions".
8. **Bar chrome:** mint top border, upward shadows, 18 px blur on gradients, theme washes → one 0.5 px primary 0.12 hairline, no shadow, no blur on named themes, no washes. SB "Bar outlines and material", "Palette".
9. **System theme:** hard-coded navy gradient and fixed blue → translucent material over the wallpaper and the OS accent. SB "Palette".
10. **App tiles:** 34 px glossy shells with border and shadow, 52 × 59 cells, radius 7 → bare 28 px icon in a 44-wide cell, fill inset 3 px top and bottom, radius 6, hover 0.08, front 0.14. SB "Apps and Start".
11. **Running indicator:** 8 × 2 bar that grows when the preview opens → 6 × 2.5 secondary or 16 × 2.5 accent for the front app, 5 px above the bar bottom; 4 × 4 dot at 0.70 when there are no windows; unchanged by the preview. SB "Indicators".
12. **Tray cells:** 39 × 46 minimum with borders, 4 × 3 padding, gap 6, 1.8 px stroke icons → intrinsic width + 16, full height, gap 0, 14 pt symbols, two-line faces with gap 3. Hover radius 6, inset 3, white 0.14 plus 0.5 px stroke (dark) or black 0.08 (light). SB "Trailing group layout", "Tray hover".
13. **Tray readings:** no numbers → the second line in 9.5 medium tabular for Usage (percent or "n/a"), CPU/memory, Disk free percent and Battery percent, with status inks. SB "Claude/Codex, System, Disk, Battery". This reverses v8's "no readings" decision; see section 7.
14. **Tray order and contents:** hard-coded set, Sound in More, no Volume, Docker, Servers, Projects, Mail or Tasks faces → [Join] [More] Wi-Fi, Volume, Claude & Codex, System, Disk, Docker, Local servers, Projects, Mail, Tasks, Battery, clock, desktop strip. Show the update cell only if depicting an update. SB "Tray contents and reorder".
15. **Clock:** centred, minimum 79 px, monospace, 13 / 10 px → two trailing-aligned lines, 11 regular secondary, intrinsic width + 16. SB "Clock / desktop".
16. **Join:** icon-only button after the clock plus a separate chevron button → one accent capsule before More: `video.fill` at 13, "Join" in 11.5 semibold, and "title · in N min" in 9.5 medium. Hover drops to accent 0.8. Right-click opens a native-style menu. SB "Join".
17. **Flyout shell:** 92 % mix tint, radius 12, outer pad 8 plus inner 12, glint and three shadow layers → opaque base plus a diagonal 0.08 wash (named themes only), radius 18, padding 18, 0.5 px inset line, one shadow at y 4, blur 12. Widths 316 / 380 / 420. Bottom 6 px above the bar, clamp 8. ST "Shared bar and flyout geometry"; SB "Common popup paint".
18. **Switcher:** bottom-anchored, top search field, keycap heading, radius 6 bordered cards, auto-fit grid → centred in the display; footer text hint; radius 11 clear cards with the selected card at accent 0.25 fill and 2.5 px stroke; thumbnails at 0.625 with radius 7; the app's column-fit algorithm; W / Q / M keys; no fade. SB "Switcher container/grid", "cards", "search", "motion".
19. **Zones overlay:** dashed 2 px outlines with radius 20, no picker → solid 1 px label-0.35 idle stroke, black 0.10 fill, target accent 0.35 with a 3 px stroke, radius up to 10 with a 1.5 inset, the 8 px gap, and the layout strip with its dwell ring and toast. SB "Overlay", "Picker/editor".
20. **Theme picker:** 12 px dots in 26 px radios, wallpaper crossfade of 0.42 s and bar crossfade of 0.36 s → a replica of the app's tile popover; instant theme application; no wallpaper change. ST "Settings that change appearance"; SB "Theme effects".

Next in line:
- Calendar panel: time at 28 light, today as a 30 px solid accent circle, 26 × 22 nav chevrons, event cards, plain footer Rows. ST "Calendar".
- Claude & Codex panel: title "AI plan usage", provider cards, 23 semibold percent, 6 px track, age and refresh in the footer. ST "Claude & Codex".
- Disk panel: 12 px bar with 1.5 px gaps, 7 px legend dots, 34 px folder rows. ST "Disk".
- Desktop strip: 10 px wide, leading 0.5 px rule at 0.25, no latched state. SB "Clock / desktop".
- Start: SF `square.grid.2x2.fill` at 18 in the theme accent, 40 wide. SB "Start".

---

## 7. Owner decisions and backing to add

### Decisions needed, each with a recommendation

1. **Hero wow.** Peek (recommended) or Zones snap.
2. **App icons in replicas.**
   - Option (a), recommended for fidelity: the first-run pins Finder, Safari and System Settings plus the fictional sample apps, using Apple's icons. This needs a trademark and usage check.
   - Option (b): fictional apps with icons drawn as flat macOS-style squircles at 28 px, with no web shell.
   - v8's glossy tiles are out either way.
3. **Readings in the bar.** Bring back example numbers in the tray faces and panels (recommended, because exactness requires them) under the "Example readings" label. This reverses the v8 decision and needs V8-83 and V8-46 revised.
4. **Naming.** "Widgets" in nav and heading (recommended: it matches the owner's language and is widely understood), or "Tray" / "Bandeja", which matches the app's Settings → Tray. The body copy always says "Settings → Tray" so the two connect.
5. **Mail, Tasks and Projects as full entries.** This closes the open INVENTORY §8 rows. The owner asked for all widgets, so the recommendation is to include them with their requirement lines. Tasks keeps V8-111's conditional wording until public availability is verified (INVENTORY §8 "Verificaciones").
6. **System theme accent and material.** Use macOS default blue as the stand-in, and tune the blur and tint from a capture.
7. **Tour step 11:** right-click → Theme (needs a new row), or the existing Themes-picker step.
8. **System skeleton** on the first open in Widgets: show it, or open straight to data (recommended).
9. **Zones editor.** Leave it out of v9 (recommended), or add a replica later with a capture.
10. **Bar alignment.** Hero bar icons left-aligned (the app default) or centred (an option). Recommendation: left; centred is never shown, so it needs no claim.

### Claims and visible behaviours that need a new backing row

Do not ship them until each has a row: claim, source `file:line` and release note.

| Proposed | Claim or behaviour | Source |
|---|---|---|
| V9-01 | Hovering a preview card brings that window forward temporarily; leaving restores it; × closes the window. | Preview.swift:143–186, 203–223, 247–273; Windows.swift:394–449 |
| V9-02 | Hero hint "Point at an app in the bar" / "Señala una app en la barra" (site microcopy, describes V8-56 behaviour) | — |
| V9-03 | Zones layout strip: hover the strip to switch layouts while dragging, plus the eight built-in layout names | ZoneLayoutStrip.swift:48–76,127–138; ZoneStripModel.swift:92–154; ZoneTemplates.swift:3–18; Config.swift:40–41 |
| V9-04 | Bar right-click menu with "Hide bar automatically", Theme and Transparency submenus | BarModule.swift:915–934 |
| V9-05 | Volume: mute, and scroll over the icon to adjust | Flyout.swift:203–214; BarModule.swift:340–344 |
| V9-06 | Wi-Fi: switch networks from the panel | Flyout.swift:162–199 |
| V9-07 | Bluetooth: connect or disconnect paired devices | Flyout.swift:217–240 |
| V9-08 | User: switch users or go to the login window | Flyout.swift:257–280 |
| V9-09 | Downloads: open, or show in Finder, the recent downloads (up to 10) | Overflow.swift:146–244 |
| V9-10 | Replica UI strings taken verbatim from `tx()`, covering every string inside replicas: More panel, switcher footer, strip, System labels and so on. One row group listing each string and its `file:line`. | various |
| V9-11 | Replica-only visible states: Dock badge mirroring on app icons, launch ghost and pulse, attention hop. These are needed **only if shown**. Recommendation: do not show badges or launch feedback in v9; attention is not shown either. | Badges.swift; LaunchFeedback.swift; AppAttention.swift |
| V9-12 | System Details screen, if "Details ›" is navigable | SystemDetails.swift:56–172 |
| V9-13 | Theme picker replica and its 3-column tile presentation (a UI depiction, not a claim; listed for traceability) | Settings/GeneralSettings.swift:83–159 |

### Rows to revise

- **V8-83 and V8-46:** allow example readings in faces (decision 3).
- **DESIGN.md §3:** System theme definition, removal of the theme washes and of the 90° rule.
- **DESIGN.md §5:** bar height 48 instead of 66/99, tile size.
- **DESIGN.md §7:** tour, panel fades, theme crossfade and reveal timings replaced by the app timings in section 6 rule 6.
- **DESIGN.md §8:** icon stroke rule, visible order including More.
- **DESIGN.md §9:** feature IDs.
- **NOTES.md:** the "Capturas pendientes" capture targets now also serve as fidelity references (rule 12).

### Do not claim

- Weather, Ethernet or Energy as separate widgets.
- Zones being on by default.
- "Every window": the switcher caps at 20.
- Previews of "all" windows: the cap is six per app.
- Tasks being generally available.
- Sentry reporting as unconditional.
