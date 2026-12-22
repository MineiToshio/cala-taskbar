// Independent acceptance contract for the live v10 prototype.
const behaviors = {
  previewOpen: [50, 'Config.swift', 'var previewDelay: Double = 0.05'],
  peek: [40, 'Preview.swift', '.now() + 0.04, execute: work'],
  peekRestore: [150, 'Preview.swift', '.now() + 0.15, execute: work'],
  previewClose: [300, 'BarModule.swift', 'timeIntervalSince(lastHover) > 0.3 {'],
  barReflow: [200, 'BarView.swift', '.easeInOut(duration: 0.2)'],
  moreReflow: [120, 'Overflow.swift', '.easeOut(duration: 0.12)'],
  settle: [150, 'BarModule.swift', '.easeOut(duration: 0.15)'],
  retire: [170, 'BarModule.swift', '.now() + 0.17, execute: work'],
  zoneSwap: [150, 'Zones/ZoneOverlay.swift', 'fadeIn: 0.15'],
  zoneDwell: [350, 'Zones/ZoneStripModel.swift', 'static let dwell = 0.35'],
  zoneToast: [1200, 'Zones/ZoneLayoutStrip.swift', 'scheduledTimer(withTimeInterval: 1.2,'],
  zoneSnap: [40, 'Zones/ZoneDragMachine.swift', 'retryIntervalNS: UInt64 = 40_000_000\n    static let settleDelay: DispatchTimeInterval = .nanoseconds(Int(retryIntervalNS))'],
  edgeDwell: [250, 'EdgeIntent.swift', 'var dwell = 0.25'],
  edgePush: [100, 'EdgeIntent.swift', 'var pushTime = 0.10'],
  edgeGap: [100, 'EdgeIntent.swift', 'var pushMaxGap = 0.10'],
  edgeAngle: [25, 'EdgeIntent.swift', 'var pushMaxAngle = 25.0'],
  edgeTravel: [8, 'EdgeIntent.swift', 'var pushMinDown = 8.0'],
  edgeStep: [6, 'EdgeIntent.swift', 'var pushStepCap = 6.0'],
  edgeAnchor: [2, 'EdgeIntent.swift', 'var anchorTolerance = 2.0'],
  quickHide: [120, 'EdgeIntent.swift', 'var quickHide = 0.12'],
  hide: [500, 'EdgeIntent.swift', 'var hideDelay = 0.5'],
  engage: [300, 'EdgeIntent.swift', 'var engageTime = 0.3'],
  joinRefresh: [15000, 'BarView.swift', '.periodic(from: .now, by: 15)'],
  agendaRefresh: [60000, 'CalendarViews.swift', '.periodic(from: .now, by: 60)'],
  // v12 pointer pacing (brief-v12 §6): clamp(650, 400 + 0.8·d, 1500) ms, top speed 1000 px/s.
  'travel-min': [650],
  'travel-base': [400],
  'travel-perPx': [.8],
  'travel-max': [1500],
  'travel-topSpeed': [1],
  // v12 fix: each travel segment moves at most 0.7 px per ms (700 px/s), a margin under 1000 px/s for sampling jitter.
  'travel-hardCap': [.7],
  // v12 sizes (brief §4): app defaults for previews and switcher cards, on a depicted 1512 × 982 display.
  'size-previewWidth': [420,'Config.swift','var previewWidth: Double = 420'],
  'size-previewMin': [300,'Settings/BarSettings.swift','range: 300...560, step: 20'],
  'size-previewMax': [560,'Settings/BarSettings.swift','range: 300...560, step: 20'],
  'size-previewAspect': [.62,'Preview.swift','.frame(width: W, height: W * 0.62)'],
  'size-switcherMaxCard': [360,'Switcher.swift','static let maxCardWidth: CGFloat = 360'],
  'size-switcherAspect': [.625,'Switcher.swift','static let aspect: CGFloat = 0.625'],
  'size-displayW': [1512],
  'size-displayH': [982],
  'size-minScale': [.42],
  'quota-critical': [10,'Theme.swift','remaining < 10 ? .critical : .attention'],
  'quota-attention': [25,'Theme.swift','remaining < 25 ? quotaText'],
};
const requiredUses = [
  'setTimeout(() => this.preview(id),uiTiming.previewOpen)',
  'setTimeout(() => this.peek(id),id ? uiTiming.peek : uiTiming.peekRestore)',
  'setTimeout(() => this.closePreview(),uiTiming.previewClose)',
  'this.chooseLayout(+option.dataset.value),uiTiming.zoneDwell',
  'zoneOverlay.removeAttribute(\'data-swap\'),uiTiming.zoneSwap',
  'drag.grid ? uiTiming.moreReflow : uiTiming.barReflow',
  'drag.grid ? uiTiming.moreReflow : uiTiming.settle',
  'drag.grid ? uiTiming.moreReflow : uiTiming.retire',
  'const color = \'var(--status-\' + quotaTone(percent)',
  'root.clientWidth >= 390',
  // The guide pointer must animate with the travel formula, not a fixed or scaled duration.
  'const duration=travelTime(Math.hypot(aim.x-from.x,aim.y-from.y))',
  '{duration,easing:travelEasing',
  "const travelEasing = 'cubic-bezier(.45,0,.25,1)';",
  // v11: every bar with app icons previews on hover (no scene gate), and callouts dismiss on their own timer.
  'if (icon) this.schedulePreview(icon.dataset.app);',
  'this.timer = setTimeout(() => this.dismiss(),this.remaining);',
  // v11 red team: the preview closes 0.3 s after the pointer leaves the icon, even along the bar.
  "if (this.previewApp && !event.relatedTarget?.closest?.('.preview-panel,.bar-app')) {",
];
// v11 site timings: callouts stay 4 s and fade in 140 ms; the keycap HUD fades in 120 ms and lingers 500 ms.
const siteTimings = {callout:{stay:4000,stayCompact:3000,fade:140,gap:10,inset:8},hud:{linger:500,fade:120}};
// v12 pacing (brief-v12 §6): every beat of the tour and the Show demos. Minimums, except dragSpeed (a maximum).
const tourPace = {
  // v12 fix round: about 400 ms before each action and about 1.4 s to watch each result; Finder is clicked within about 3 s.
  minimum: {captionLead:600,settle:400,press:140,observe:1400,observeSurface:1400,betweenSteps:300,previewPeek:450,optionToTab:600,tabInterval:1000,
    holdRelease:700,grabDwell:450,pull:500,overlayPause:800,glide:1400,targetHold:1000,peekSweep:900,typing:220,stripMove:1000,stripOption:600,
    layoutHold:900,stripGlide:1200},
  maximum: {dragSpeed:450},
  // The last widget panel closes after the end card shows, within 1.5 s (v11 red team #5).
  widgetClose: [600,1500],
  // About 25 s for the 4 steps (owner: about 26 s or less).
  total: [20000,26000],
  // Waits follow the wall clock: at 2 fps a 1200 ms wait still lasts 1200 ms, and a 400 ms pause adds 400 ms.
  clock: {fps:2,wait:1200,pausedWait:600,pause:400,tolerance:250},
};
const media = [
  '(max-width: 520px)', '(max-width: 670px)', '(max-width: 710px)', '(max-width: 767px)',
  '(max-width: 850px)', '(max-width: 419px)', '(max-width: 379px)', '(min-width: 711px)', '(min-width: 1024px)', '(max-width: 1023px)',
  '(max-width: 1023px) and (max-height: 699px)', '(max-width: 359px)',
  '(prefers-color-scheme: light)', '(prefers-reduced-motion: reduce)', '(prefers-reduced-motion: no-preference)',
];
const requiredRules = {
  ':root': ['--r-window','--desktop-shadow','--font','--mono','--section'],
  'body': ['font','color'],
  '.wrap': ['width'],
  '.hero-copy h1': ['font-size','font-weight','letter-spacing'],
  '.hero-stage': ['height','position'],
  '.hero-action-cell': ['height','position'],
  '.hero-stage .desktop-windows': ['left','right','bottom'],
  '.desktop-windows': ['pointer-events'],
  '.tray-settings': ['max-width','padding-top','row-gap'],
  '.settings-list h4': ['height'],
  '.settings-item': ['height'],
  '.replica .settings-handle': ['width','height'],
  '.agenda-event .native-badge': ['font-size'],
  '.replica .agenda-event button': ['border-top-left-radius','font-size'],
  '.join-pill small': ['font-size'],
  '.site-nav': ['display','column-gap'],
  '.lower-install-heading': ['display','grid-template-columns','column-gap'],
  '.lower-dmg-steps': ['grid-template-columns'],
  '.v9-chapter': ['grid-template-columns','column-gap'],
  '.v9-chapter:nth-of-type(2n)': ['grid-template-columns'],
  '.explorer': ['grid-template-columns','column-gap'],
  '.native-bar[data-autohide]': ['transition-duration'],
  '.native-bar': ['height','position','z-index','bottom','background'],
  '.preview-panel': ['position','z-index','bottom'],
  '.native-shell': ['border-top-left-radius','box-shadow'],
  '.flyout': ['position','z-index','bottom','padding-top'],
  '.switcher': ['position','z-index','padding-top'],
  '.more-grid': ['grid-template-columns','grid-auto-rows'],
  '.zone-overlay': ['position','z-index','animation-duration'],
  '.zone-overlay[data-swap]': ['animation-duration'],
  '.dwell-ring circle:last-child': ['animation-duration'],
  '.zone-picker': ['position','z-index'],
  '.guide-pointer': ['position','z-index'],
  '.tour-pointer': ['transform-origin'],
  '.theme-picker': ['grid-template-columns','width','column-gap'],
};
const breakpoints = [
  ['.lower-install-heading','grid-template-columns','(max-width: 710px)'],
  ['.lower-dmg-steps','grid-template-columns','(min-width: 711px)'],
];
const cssTimings = [
  ['.native-bar[data-autohide]','transition-duration','0.18s','BarModule.swift','ctx.duration = 0.18'],
  ['.zone-overlay','animation-duration','0.12s','Zones/ZoneOverlay.swift','fadeIn: 0.12'],
  ['.zone-overlay[data-swap]','animation-duration','0.15s','Zones/ZoneOverlay.swift','fadeIn: 0.15'],
  ['.dwell-ring circle:last-child','animation-duration','0.35s','Zones/ZoneStripModel.swift','static let dwell = 0.35'],
  ['.tour-pointer','transform-origin','2px 1px'],
];
const namedThemes = {
  graphite:['#2b2d31','#1e1f22','#5b9dff'], midnight:['#141b3a','#0b1026','#7c9cff'],
  ocean:['#0e7490','#1d4ed8','#7df9ff'], sunset:['#f97316','#db2777','#fff1b8'],
  forest:['#14532d','#365314','#a3e635'], lavender:['#7c3aed','#c026d3','#f5d0fe'],
  candy:['#fbcfe8','#bae6fd','#db2777'], snow:['#f8fafc','#e2e8f0','#2563eb'],
};
module.exports = {behaviors,requiredUses,media,requiredRules,breakpoints,cssTimings,namedThemes,tourPace,siteTimings};
