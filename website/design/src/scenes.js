// SB: display, bar, live thumbnail, switcher and Zones share the same model.
const scheme = matchMedia('(prefers-color-scheme:light)');
const reduce = matchMedia('(prefers-reduced-motion:reduce)');
const themes = ['system','graphite','midnight','ocean','sunset','forest','lavender','candy','snow'];
const setPreference = (key,value) => { try { localStorage.setItem(key,value); } catch {} };
const preference = key => { try { return localStorage.getItem(key); } catch { return null; } };
let theme = themes.includes(preference('cala-website-theme')) ? preference('cala-website-theme') : 'system';
let transparency = 0;
const now = new Date();
let finderAllowed = true;
// v12 (brief §4): previews and switcher cards use the app defaults on a depicted 1512 × 982 display, scaled by s.
const uiSizes = Object.freeze({previewWidth:420,previewMin:300,previewMax:560,previewAspect:0.62,switcherMaxCard:360,switcherAspect:0.625,displayW:1512,displayH:982,minScale:0.42});
// SwitcherLayout.layout(count:screen:) from Switcher.swift:68–80, ties going to more columns.
function switcherLayout(count,width = uiSizes.displayW,height = uiSizes.displayH) {
  const n = Math.max(count,1), availW = width * .92 - 28, availH = height * .85 - 28 - 34;
  let best = {cols:1,width:120};
  for (let cols = 1; cols <= Math.min(n,6); cols++) {
    const rows = Math.ceil(n / cols);
    const byW = (availW - (cols - 1) * 8) / cols - 16, byH = (availH - (rows - 1) * 8) / rows - 40;
    const w = Math.min(uiSizes.switcherMaxCard,byW,byH / uiSizes.switcherAspect);
    if (w > best.width || w === best.width && cols > best.cols) best = {cols,width:w};
  }
  return best;
}
const uiTiming = Object.freeze({
  previewOpen:50, peek:40, peekRestore:150, previewClose:300,
  barReflow:200, moreReflow:120, settle:150, retire:170,
  zoneSwap:150, zoneDwell:350, zoneToast:1200, zoneSnap:40,
  edgeDwell:250, edgePush:100, edgeGap:100, edgeAngle:25, edgeTravel:8, edgeStep:6, edgeAnchor:2,
  quickHide:120, hide:500, engage:300, joinRefresh:15000, agendaRefresh:60000
});
// Example meetings stay inside one calendar day, so the agenda never shows a range across midnight.
function dayMeeting(base,offset) {
  const day = new Date(base.getFullYear(),base.getMonth(),base.getDate());
  return new Date(Math.max(+day,Math.min(+addMinutes(day,24*60-31),+addMinutes(base,offset))));
}
const initialMeeting = dayMeeting(now,-5);
const minutesUntil = date => Math.ceil((+date - Date.now()) / 60_000);

function announce(message) { document.querySelector('#replica-announcement').textContent = message; }

const windowSeed = {
  studio:['browser','studio','#369ff1',[.22,.16,.62],[.10,.17,.86]],
  library:['browser','library','#179983',[.33,.14,.48]],
  notes:['notes','notesTitle','#d0a02a',[.02,.03,.56]],
  files:['files','documents','#369ff1',[.02,.03,.56],[.03,.03,.84]],
  terminal:['terminal','console','#1d1d1d',[.60,.50,.38]],
  'mail-window':['mailApp','inbox','#45a5d9',[.13,.15,.58]],
  'preview-window':['previewApp','previewDoc','#bcbccc',[.17,.13,.61]]
};
const heroPlaces = {
  // Notes sits just below Terminal, so its title bar is never covered (v12 fix round #7).
  files:[.02,8,.30], studio:[.24,48,.40], terminal:[.68,16,.28],
  notes:[.74,region => 16 + Math.min(760,region.width*.28)*(region.height < 420 ? .55 : .62) + 10,.24],
  'mail-window':[.30,24,.42], 'preview-window':[.34,32,.40], library:[.30,40,.42]
};
// Phones: the front window at 88 % width, the others cascading behind with only their 24 px title bars showing.
const heroCompactPlaces = {files:[.06,8,.88], studio:[.06,32,.88], terminal:[.06,56,.88], notes:[.06,56,.88], 'mail-window':[.06,56,.88], 'preview-window':[.06,56,.88], library:[.06,56,.88]};
// The Taskbar chapter has its own desktop: two Safari windows and Notes, none of the hero's Finder scene.
const scenePlaces = {themes:{studio:[.30,.08,.52],library:[.06,.20,.46]},taskbar:{studio:[.38,.16,.46],library:[.05,.07,.42],notes:[.71,.05,.25]},switcher:{files:[.04,.06,.42],studio:[.28,.14,.46],terminal:[.62,.36,.34]}};
// v11 Features: reduced but real bar configurations, as a user can set them (fewer pinned apps; tray items hidden).
const sceneBars = {
  taskbar:{apps:['files','browser','notes'],faces:['wifi','volume','battery']},
  switcher:{apps:['files','browser','notes','terminal'],faces:['wifi','battery']},
  zones:{apps:['files','notes'],faces:[]},
  themes:{apps:['files','browser','notes','terminal'],faces:['wifi','volume','battery']}
};
const sceneSeeds = {
  hero:['studio','terminal','notes','files','mail-window','preview-window','library'],
  taskbar:['studio','library','notes'], switcher:['studio','library','files','terminal','notes'],
  zones:['files','notes'], tray:[], widgets:[], placement:[], themes:['studio','library']
};
function samples() {
  return {
    wifi:true,network:'Studio Network',sound:true,volume:63,brightness:68,bluetooth:true,devices:['Studio Headphones'],
    lowPower:false,keyboard:'US',profile:'Alex Rivera',trash:4,metric:'processor',systemExpanded:false,month:0,stopped:[],
    docker:true,dockerChanges:{},dockerRemoved:new Set(),dockerConfirm:null,dockerCollapsed:[],dockerTab:'containers',projectTab:'activity',projectOpen:null,
    mailRead:[],mailRemoved:[],mailSelected:[],mailOpen:null,mailUnread:[],taskList:'Studio',taskDetails:{},taskDates:fixtureTaskDates('Studio'),taskDone:[],taskAdding:false,taskEditing:null,taskEdits:{},customTasks:[]
  };
}
const layouts = [
  ['columns',[[0,0,.5,1],[.5,0,.5,1]]],['thirds',[[0,0,1/3,1],[1/3,0,1/3,1],[2/3,0,1/3,1]]],
  ['grid',[[0,0,.5,.5],[.5,0,.5,.5],[0,.5,.5,.5],[.5,.5,.5,.5]]],
  ['mainSide',[[0,0,2/3,1],[2/3,0,1/3,1]]],['sideMain',[[0,0,1/3,1],[1/3,0,2/3,1]]],
  ['rows',[[0,0,1,.5],[0,.5,1,.5]]],['stacked',[[0,0,.5,1],[.5,0,.5,.5],[.5,.5,.5,.5]]],
  ['wide',[[0,0,.25,1],[.25,0,.5,1],[.75,0,.25,1]]]
];
function layoutIcon(index) {
  return `<svg class="zone-picture" viewBox="0 0 26 16" aria-hidden="true"><rect class="zone-screen" x=".3" y=".3" width="25.4" height="15.4" rx="1"/>${layouts[index][1].map(([x,y,w,h]) =>
    `<rect x="${1+x*24}" y="${1+y*14}" width="${w*24-.35}" height="${h*14-.35}" rx=".35" class="zone-picture-cell"/>`).join('')}</svg>`;
}
const pointerArt = `<svg class="guide-pointer" viewBox="0 0 18 24" aria-hidden="true" hidden><path d="M2 1v18l4.4-4.3 3.7 7.8 2.8-1.3-3.6-7.4 6.2-.4Z" fill="#111" stroke="#fff" stroke-width="1" stroke-linejoin="round"/></svg>`;
const handArt = '<path d="M5 13V7a1.5 1.5 0 0 1 3 0v4-8a1.5 1.5 0 0 1 3 0v7-4a1.3 1.3 0 0 1 2.6 0v5-2a1.3 1.3 0 0 1 2.6 0v6c0 4-2 7-5 7H8l-5-7a1.5 1.5 0 1 1 2-2Z" fill="#fff" stroke="#111" stroke-width="1"/>';
// Mirrors ZonePicking.span: a shared side connects cells, a shared corner does not.
function connectedSpan(zones,anchor,target) {
  const [a,b] = [zones[anchor],zones[target]];
  const x = Math.min(a[0],b[0]), y = Math.min(a[1],b[1]);
  const right = Math.max(a[0]+a[2],b[0]+b[2]), bottom = Math.max(a[1]+a[3],b[1]+b[3]);
  const tolerance = .002, roundoff = 4 * Number.EPSILON;
  const contained = zones.map(([left,top,w,h],index) =>
    left >= x-tolerance && top >= y-tolerance && left+w <= right+tolerance && top+h <= bottom+tolerance ? index : -1
  ).filter(index => index >= 0);
  const reached = new Set([anchor]), frontier = [anchor];
  while (!reached.has(target) && frontier.length) {
    const [left,top,w,h] = zones[frontier.pop()];
    for (const index of contained) {
      if (reached.has(index)) continue;
      const [l,t,width,height] = zones[index];
      const overlapX = Math.min(left+w,l+width)-Math.max(left,l);
      const overlapY = Math.min(top+h,t+height)-Math.max(top,t);
      if (overlapX >= -roundoff && overlapY >= -roundoff && (overlapX > roundoff || overlapY > roundoff)) {
        reached.add(index);
        frontier.push(index);
      }
    }
  }
  return {bounds:[x,y,right-x,bottom-y],members:reached.has(target) ? [...new Set([anchor,target,...contained])] : null};
}

// v11 callout: the website explaining what Cala would do (brief-v11 §4). One per host, tagged "Demo".
// A prompt stays until its outcome; a message stays calloutTiming.stay ms, pauses on hover or focus,
// and is dismissed by Esc, a click elsewhere or the next callout.
const calloutTiming = Object.freeze({stay:4000,stayCompact:3000,fade:140,gap:10,inset:8});
const phoneLayout = matchMedia('(max-width: 767px)');
const callouts = new Set();
class Callout {
  constructor(host,field = () => host.getBoundingClientRect()) {
    this.host = host;
    this.field = field;
    this.node = document.createElement('div');
    this.node.className = 'cala-callout';
    this.node.setAttribute('role','status');
    this.node.setAttribute('aria-live','polite');
    this.node.hidden = true;
    host.append(this.node);
    this.prompt = null;
    this.message = null;
    for (const [type,hold] of [['pointerenter',true],['pointerleave',false],['focusin',true],['focusout',false]])
      this.node.addEventListener(type,() => this.hold(hold));
    callouts.add(this);
  }
  show(options) {
    for (const other of callouts) if (other !== this && other.message) other.dismiss();
    this.message = options;
    // Phones use the compact variant: title only, 3 s (brief-v12 §2).
    this.remaining = phoneLayout.matches ? calloutTiming.stayCompact : calloutTiming.stay;
    this.held = this.node.matches(':hover');
    this.render(true);
    this.arm();
  }
  setPrompt(options) {
    const same = JSON.stringify(options && {...options,anchor:null}) === JSON.stringify(this.prompt && {...this.prompt,anchor:null});
    this.prompt = options;
    if (!this.message) this.render(!same);
  }
  dismiss() {
    clearTimeout(this.timer);
    if (!this.message) return;
    this.message = null;
    this.render(true);
  }
  arm() {
    clearTimeout(this.timer);
    if (this.held || !this.message) return;
    this.started = performance.now();
    this.timer = setTimeout(() => this.dismiss(),this.remaining);
  }
  hold(on) {
    if (!this.message) return;
    if (on && !this.held) { clearTimeout(this.timer); this.remaining -= performance.now() - this.started; }
    this.held = on;
    if (!on) this.arm();
  }
  render(changed = false) {
    const current = this.message || this.prompt;
    if (!current) { this.node.hidden = true; delete this.node.dataset.shown; this.node.removeAttribute('data-kind'); return; }
    if (!this.node.isConnected) this.host.append(this.node);
    const anchor = typeof current.anchor === 'function' ? current.anchor() : current.anchor;
    if (!anchor || !anchor.isConnected || !anchor.getClientRects().length) { this.node.hidden = true; return; }
    const glyph = current.glyph || anchor.querySelector?.('img.app-image,svg.icon')?.outerHTML || '';
    if (changed || this.node.hidden) {
      this.node.dataset.kind = this.message ? 'message' : 'prompt';
      this.node.toggleAttribute('data-compact',Boolean(current.compact) || phoneLayout.matches);
      this.node.innerHTML = `<span class="callout-glyph" aria-hidden="true">${glyph}</span><span class="callout-text"><strong>${esc(current.title)}</strong>${current.body ? `<small>${esc(current.body)}</small>` : ''}</span><em class="callout-tag">${esc(t('v11.demoTag'))}</em><i class="callout-tail" aria-hidden="true"></i>`;
      delete this.node.dataset.shown;
    }
    this.node.hidden = false;
    this.place(anchor,current.row,current.side?.(),current.below);
    if (!this.node.dataset.shown) requestAnimationFrame(() => { if (!this.node.hidden) this.node.dataset.shown = ''; });
  }
  place(anchor,row,side,preferBelow = false) {
    const field = this.field(), host = this.host.getBoundingClientRect(), a = anchor.getBoundingClientRect();
    const w = this.node.offsetWidth, h = this.node.offsetHeight, {gap,inset} = calloutTiming;
    this.node.toggleAttribute('data-side',Boolean(side));
    if (side) {
      // Beside a container (e.g. the More panel) so the callout never hides its neighbours; the tail points at the anchor.
      const box = side.getBoundingClientRect(), cy = a.top + a.height / 2;
      const left = Math.max(field.left + inset,box.left - gap - w);
      const top = Math.max(field.top + inset,Math.min(field.bottom - inset - h,cy - h / 2));
      this.node.removeAttribute('data-below');
      this.node.style.left = left - host.left + 'px';
      this.node.style.top = top - host.top + 'px';
      this.node.style.setProperty('--tail-y',Math.max(14,Math.min(h - 14,cy - top)) + 'px');
      return;
    }
    const cx = a.left + a.width / 2;
    let left = row ? a.left : cx - w / 2;
    let top = a.top - gap - h, below = false;
    // preferBelow: open under the target (with the tail pointing up at it) when the space above holds its neighbours.
    if (preferBelow && a.bottom + gap + h <= field.bottom - inset || top < field.top + inset) { top = a.bottom + gap; below = true; }
    // A cause in the full-width bar (Start, the clock) may sit under the screen's side insets: clamp sideways to
    // the stage instead, so the tail still lands on it. Vertically the callout always stays inside the screen.
    const across = anchor.closest?.('.native-bar') ? host : field;
    left = Math.max(across.left + inset,Math.min(across.right - inset - w,left));
    top = Math.max(field.top + inset,Math.min(field.bottom - inset - h,top));
    this.node.toggleAttribute('data-below',below);
    this.node.style.left = left - host.left + 'px';
    this.node.style.top = top - host.top + 'px';
    // The tail points at the cause even when the panel is clamped to the screen.
    this.node.style.setProperty('--tail',Math.max(12,Math.min(w - 12,cx - left)) + 'px');
  }
  refresh() { if (!this.node.hidden) this.render(); }
}
document.addEventListener('keydown',event => { if (event.key === 'Escape') for (const item of callouts) item.dismiss(); });
document.addEventListener('pointerdown',event => {
  for (const item of callouts) if (item.message && !item.node.contains(event.target)) item.dismiss();
},true);
addEventListener('resize',() => { for (const item of callouts) item.refresh(); });

// A fixed point (where a menu was invoked) used as a callout anchor.
// A pointer that already ended cannot be captured (NotFoundError); the drag then follows the bubbling events instead.
const capturePointer = (node,id) => { try { node.setPointerCapture(id); } catch {} };
function pointAnchor(event,fallback) {
  const box = fallback?.getBoundingClientRect?.();
  const x = event?.clientX || (box ? box.left + box.width / 2 : 0), y = event?.clientY || (box ? box.top : 0);
  const rect = {left:x,right:x,top:y,bottom:y,width:0,height:0,x,y};
  return {isConnected:true,getClientRects:() => [rect],getBoundingClientRect:() => rect,querySelector:() => null};
}
class Display {
  constructor(root) {
    this.root = root;
    this.name = root.dataset.scene;
    this.sample = samples();
    const start = ['hero','widgets'].includes(this.name) ? initialMeeting : dayMeeting(now,6);
    this.events = [
      {start,end:addMinutes(start,30),url:'https://meet.google.com/abc-defg-hij',name:'meeting',color:'#0a84ff'},
      {start:new Date(now.getFullYear(),now.getMonth(),now.getDate()+1,10,30),url:null,name:'workBlock',color:'#a285ec'}
    ];
    this.events[1].end = addMinutes(this.events[1].start,45);
    this.dockMailBadge = 3;
    this.windowNodes = new Map();
    this.windows = this.seedWindows();
    this.front = sceneSeeds[this.name][0];
    this.order = sceneBars[this.name]?.apps.slice() || ['files','browser','mailApp','notes','terminal','previewApp'];
    this.running = new Set(this.order);
    this.pinned = new Set(['files','browser']);
    if (this.name === 'hero') { this.pinned.add('mailApp'); this.running.delete('mailApp'); }
    this.faceOrder = [];
    this.taskLists = new Map();
    this.sample.quota = {pending:[false,false],observed:[+now,+now],resets:[+addMinutes(now,129),+addMinutes(now,5166)]};
    this.added = [];
    this.hiddenFaces = [];
    this.moreOrder = [...moreDefaults.slice(0,3),'disk','docker','tasks',...moreDefaults.slice(3)];
    this.previewApp = '';
    this.panelId = '';
    this.anchor = '';
    this.zoneLayout = 0;
    this.root.classList.add('replica','display');
    if (['hero','taskbar','switcher','zones'].includes(this.name)) this.root.tabIndex = 0;
    this.root.innerHTML = `<svg class="landscape" viewBox="0 0 1440 840" preserveAspectRatio="xMidYMid slice" aria-hidden="true"><use href="#cala-landscape"/></svg>
      <div class="desktop-windows"></div><div class="native-bar"></div>
      <div class="bar-edge" hidden></div><div class="preview-panel native-shell" hidden></div>
      <div class="flyout native-shell" tabindex="-1" hidden></div><div class="switcher native-shell" hidden></div>
      <input class="switch-input" type="text" tabindex="-1" hidden autocomplete="off" spellcheck="false">
      <div class="zone-overlay" hidden></div><div class="zone-picker" hidden></div><div class="zones-toast" hidden></div>
      <div class="native-menu" role="menu" hidden></div>${this.name === 'hero' ? '' : '<div class="guide-pointer tour-pointer" hidden aria-hidden="true"><svg viewBox="0 0 18 24"></svg></div>'}`;
    for (const name of ['native-bar','bar-edge','preview-panel','flyout','switcher','switch-input','zone-overlay','zone-picker','zones-toast','native-menu']) {
      this[name.replace(/-([a-z])/g,(_,letter) => letter.toUpperCase())] = this.root.querySelector('.' + name);
    }
    this.layer = this.root.querySelector('.desktop-windows');
    if (this.name === 'hero') this.layer.insertAdjacentHTML('afterbegin','<p class="desktop-note" data-i18n="normal" aria-hidden="true"></p>');
    this.hint = this.name === 'hero';
    this.callout = new Callout(this.root,() => this.name === 'hero' ? this.region() : this.root.getBoundingClientRect());
    this.root.addEventListener('click',event => this.click(event));
    this.root.addEventListener('dblclick',event => {
      const title = event.target.closest('.desktop-windows .sample-title');
      if (title && !event.target.closest('button')) this.changeWindow(this.windows.find(w => w.id === title.closest('[data-window]').dataset.window),'maximize');
    });
    this.root.addEventListener('pointerover',event => this.over(event));
    this.root.addEventListener('pointerout',event => this.out(event));
    this.root.addEventListener('pointerdown',event => { this.initialSnapshot = false; this.down(event); });
    this.root.addEventListener('pointermove',event => this.move(event));
    this.root.addEventListener('pointerup',event => this.up(event));
    this.root.addEventListener('pointercancel',event => this.up(event,true));
    this.root.addEventListener('lostpointercapture',event => { if (this.drag?.hero) this.up(event,true); });
    this.root.addEventListener('focusin',event => {
      if (event.target.matches('.more-grid .tray-face')) this.rove(event.target);
    });
    this.root.addEventListener('contextmenu',event => this.context(event));
    this.root.addEventListener('auxclick',event => {
      const card = event.target.closest('[data-peek]');
      if (card && event.button === 1) { event.preventDefault(); this.closeWindow(card.dataset.peek); }
    });
    this.root.addEventListener('keydown',event => {
      if (event.key === 'Meta' && this.zonePoint && !this.zoneOverlay.hidden) this.pickZone(...this.zonePoint,true);
      this.key(event);
    });
    this.root.addEventListener('keyup',event => {
      if (event.key === 'Alt' && this.switchState?.shortcut) this.commitSwitcher();
      if (event.key === 'Meta' && this.zonePoint && !this.zoneOverlay.hidden) this.pickZone(...this.zonePoint,false);
      if (event.key === 'Shift' && this.drag?.window && !this.drag.right) this.hideZones();
    });
    this.root.addEventListener('input',event => this.input(event));
    this.root.addEventListener('submit',event => {
      if (!event.target.matches('[data-task-form]')) return;
      event.preventDefault();
      const fields = new FormData(event.target);
      const entry = fields.get('task').trim();
      const index = this.sample.taskEditing ?? tasksFor(this.sample).length;
      if (entry) {
        if (this.sample.taskEditing === null) this.sample.customTasks.push(entry);
        else this.sample.taskEdits[this.sample.taskEditing] = entry;
      }
      this.sample.taskDetails[index] = fields.get('details') || '';
      this.sample.taskDates[index] = fields.get('due') || '';
      this.sample.taskEditing = null;
      this.sample.taskAdding = false;
      this.renderPanel();
    });
    this.root.addEventListener('wheel',event => {
      if (event.target.closest('[data-face=volume]')) {
        event.preventDefault();
        this.sample.volume = Math.max(0,Math.min(100,this.sample.volume + (-event.deltaY * (event.deltaMode === 0 ? .4 : 3))));
        this.updateFaces();
        const input = this.flyout.querySelector('input[data-range=sound]');
        if (input) {
          input.value = this.sample.volume;
          input.style.setProperty('--fill',this.sample.volume + '%');
        }
      }
    },{passive:false});
    this.size = new ResizeObserver(() => this.resize());
    this.size.observe(root);
    if (this.name === 'hero') this.size.observe(this.layer);
  }
  seedWindows() {
    return sceneSeeds[this.name].map((id,i) => {
      const [app,title,color,place,compactPlace] = windowSeed[id];
      const position = this.name === 'zones' && id === 'files' ? [.42,.29,.50] : scenePlaces[this.name]?.[id] || place;
      return {id,app,title,color,place:position,compactPlace,z:20-i,
        // The hero's second Safari window (Theme Gallery) rests minimized, so Safari's preview shows two cards.
        minimized:this.name==='hero' && (id === 'library' || this.root.clientWidth<520 && ['notes','terminal'].includes(id)),
        closed:this.name === 'hero' && ['mail-window','preview-window'].includes(id)};
    });
  }
  resize() {
    const height = this.root.clientHeight;
    const width = this.root.clientWidth;
    const small = width < 520;
    const screen = this.name === 'hero' ? this.layer.getBoundingClientRect() : null;
    const screenKey = screen ? [screen.top-this.root.getBoundingClientRect().top,screen.width,screen.height].map(Math.round).join() : '';
    if (width !== this.width || height !== this.height || screenKey !== this.screenKey) {
      this.screenKey = screenKey;
      this.height = height;
      this.width = width;
      this.small = small;
      this.renderBar();
      this.renderWindows();
      if (this.previewApp) this.preview(this.previewApp);
      if (this.panelId) this.renderPanel();
      if (this.switchState) this.renderSwitcher();
      if (!this.zoneOverlay.hidden) this.paintZones(true);
      if (this.name==='widgets') updateFullSize(this);
    }
  }
  applyTheme() {
    this.root.dataset.theme = theme;
    this.root.dataset.appearance = ['candy','snow'].includes(theme) || theme === 'system' && scheme.matches ? 'light' : 'dark';
    this.root.style.setProperty('--bar-strength',(100 - transparency) + '%');
    const accent = getComputedStyle(this.root).getPropertyValue('--theme-accent').trim();
    const brightness = accent.slice(1).match(/../g).map(pair => parseInt(pair,16)/255)
      .map(value => value <= .04045 ? value/12.92 : ((value+.055)/1.055)**2.4);
    const luminance = .2126*brightness[0]+.7152*brightness[1]+.0722*brightness[2];
    const contrast = 1.05/(luminance+.05);
    this.root.style.setProperty('--join-ink',contrast >= 4 || contrast >= (luminance+.05)/.056 ? '#fff' : '#121212');
  }
  visibleApps() {
    if (this.name === 'tray' || this.name === 'placement') return [];
    if (this.name === 'widgets') return this.small || this.width < 690 ? [] : this.order.slice(0,2);
    const order = this.order.filter(id => this.running.has(id) || this.pinned.has(id));
    if (!this.small) return order;
    // Phones: a real narrow configuration, four pinned apps (brief-v12 §2).
    if (this.name === 'hero') return ['files','browser','mailApp','notes'].filter(id => order.includes(id));
    const compact = order.filter(id => (this.guideApps || ['files','browser','notes']).includes(id));
    return compact.slice(0,this.root.clientWidth >= 390 ? 3 : 2);
  }
  placement() { return this.privatePlacement || (['hero','tray','widgets','placement'].includes(this.name) ? trayPlacement : null); }
  visibleFaces() {
    // The widget sheet shows only the widget it is about (the clock is always there for Calendar).
    if (this.name === 'widgets') return this.catalogActive && this.catalogActive !== 'calendar' ? [this.catalogActive] : [];
    const placement = this.placement();
    if (placement) {
      if (!placement.trayOn) return [];
      if (!this.small) return placement.bar;
      if (this.name === 'widgets') return placement.bar.filter(id=>id===this.catalogActive || id==='wifi');
      const priority = placement.bar.filter(id=>['wifi','battery','downloads','disk'].includes(id));
      if (['tray','placement'].includes(this.name)) return priority.slice(0,3);
      // Phones keep CPU and memory beside Join, so the tour's widget step works at every width.
      // Phones keep every tray item in More, so the bar fits four apps, More and the clock.
      if (this.name === 'hero') return [];
      return this.joinVisible() ? priority.filter(id=>id==='downloads') : priority.slice(0,2);
    }
    const result = sceneBars[this.name] ? sceneBars[this.name].faces.slice() : this.small ? ['wifi',...(this.name === 'widgets' ? ['system'] : []),'battery'] :
      ['wifi','volume','claude-codex','system','servers','projects','mail','battery'];
    if (this.name === 'themes' && !result.includes('system')) result.splice(1,0,'system');
    if (this.small && this.name !== 'tray' && !sceneBars[this.name] && this.joinVisible()) {
      result.splice(0,result.length,...(this.name === 'widgets' ? ['system'] : []));
    }
    const ids = [...new Set([...this.faceOrder,...result,...this.added])];
    return ids.filter(id => (result.includes(id) || this.added.includes(id)) && !this.hiddenFaces.includes(id) && !this.movedToMore?.includes(id));
  }
  availableMore() {
    if (this.name === 'widgets') return [];
    const placement = this.placement();
    if (placement) return !placement.trayOn ? [] : this.name === 'hero' && this.small ? [...placement.bar,...placement.more] : placement.more;
    if (sceneBars[this.name]) return [];
    const faces = this.visibleFaces();
    const fallback = this.name === 'widgets' ? barDefaults : this.small && this.name !== 'tray' ? barDefaults : ['disk','docker','tasks'];
    return [...new Set([...this.moreOrder,...fallback])].filter(id => !faces.includes(id) && !this.hiddenFaces.includes(id));
  }
  faceBody(id) {
    const reading = (glyph,value = '') => `<span class="face-stack">${icon(glyph)}${value ? `<span class="face-reading">${value}</span>` : ''}</span>`;
    if (id === 'more') return icon('more');
    if (id === 'calendar') return '<span class="face-clock"><time data-clock></time><time data-short-date></time></span>';
    if (id === 'wifi') return icon(this.sample.wifi && this.sample.network ? 'wifi' : 'wifi-off');
    if (id === 'bluetooth') return icon(this.sample.bluetooth ? 'bluetooth' : 'bluetooth-off');
    if (id === 'keyboard') return `<span class="face-language">${this.sample.keyboard}</span>`;
    if (id === 'claude-codex') return `<span class="face-providers">${reading('provider-spark','63%')}${reading('provider-prompt','31%')}</span>`;
    if (id === 'system') return reading('cpu','21%');
    if (id === 'disk') return reading('disk','29%');
    if (id === 'battery') return reading('battery','72%');
    if (id === 'docker') return '<span class="docker-face' + (this.sample.docker && !this.sample.dockerRemoved.has('redis') && !this.sample.dockerChanges.redis ? ' docker-running' : '') + '">' + reading('whale',this.sample.docker ? String(visibleContainers(this.sample).filter(([name,,on]) => this.sample.dockerChanges[name] ?? on).length) : '') + '</span>';
    if (id === 'servers') return reading('rack',this.sample.stopped.length < 3 ? String(3-this.sample.stopped.length) : '');
    if (id === 'mail') return reading('envelope',String(sampleMessages.filter((_,i)=>unreadMail(this.sample,i)).length || ''));
    if (id === 'tasks') return reading('checklist',dueTasks(this.sample) || '');
    if (id === 'projects') return reading('code','2');
    if (id === 'volume') return icon(!this.sample.sound || this.sample.volume === 0 ? 'speaker.fill' : this.sample.volume < 34 ? 'speaker.wave.1.fill' : this.sample.volume < 67 ? 'sound' : 'speaker.wave.3.fill');
    return icon(widgetById[id][1]);
  }
  face(id,inMore = false,index = 0) {
    const name = id === 'more' ? a('more') : widgetName(id);
    const tab = inMore ? index > 0 ? -1 : 0 : 0;
    return `<button type="button" class="tray-face" data-face="${id}" tabindex="${tab}" aria-label="${name}">${this.faceBody(id)}</button>`;
  }
  renderBar() {
    const active = this.windows.find(window => window.id === this.front && !window.closed && !window.minimized);
    const leading = this.visibleApps().map(id => {
      const windows = this.windows.filter(window => window.app === id && !window.closed);
      return `<button type="button" class="bar-app" data-app="${id}" aria-label="${esc(appName(id))}"
        ${this.running.has(id) ? windows.length ? 'data-running' : 'data-running data-no-windows' : ''}
        ${active?.app === id ? 'data-active' : ''}>${appImage(id)}${id === 'mailApp' && this.dockMailBadge ? `<sup class="mail-app-badge">${this.dockMailBadge}</sup>` : ''}</button>`;
    }).join('');
    const trayOn = this.placement()?.trayOn !== false;
    this.nativeBar.innerHTML = `<div class="bar-leading"><button type="button" class="bar-start" data-action="start" aria-label="${a('startMenu')}">${icon('grid')}</button>${leading}</div><div class="bar-spacer"></div>
      <div class="bar-trailing">${trayOn && this.joinVisible() && !['tray','placement'].includes(this.name) && !sceneBars[this.name] ? this.joinFace() : ''}${this.availableMore().length ? this.face('more') : ''}
      ${this.visibleFaces().map(id => this.face(id)).join('')}${trayOn ? this.face('calendar') : ''}
      <button class="desktop-edge" type="button" data-action="desktop" aria-label="${a('showDesktop')}"></button></div>`;
    this.updateClock();
    this.fitBar();
  }
  meetingTitle() {
    const title = t('v12.content.meeting');
    return esc(title.length > 22 ? title.slice(0,21) + '…' : title);
  }
  get meeting() { return this.events[0].start; }
  set meeting(start) {
    this.events[0].start = start;
    this.events[0].end = addMinutes(start,30);
  }
  joinVisible() {
    // Phones show no Join capsule; the meeting is later today and Calendar still lists it (brief-v12 §2, D3).
    if (this.name === 'hero' && this.small) return false;
    const {start,end,url} = this.events[0];
    const clock = Date.now();
    return this.placement()?.trayOn !== false && Boolean(url) && +start - clock <= 300_000 && clock < +end && +start !== this.hiddenMeeting;
  }
  joinFace() {
    return `<button type="button" class="tray-face join-pill" data-face="join" tabindex="${'0'}">${icon('video')} <span>${a('join')}
      <small>${this.meetingTitle()} · ${minutesUntil(this.meeting) > 0 ? label('inMinutes',{count:minutesUntil(this.meeting)}) : a('nowBar')}</small></span></button>`;
  }
  updateFaces() {
    this.root.querySelectorAll('[data-face]').forEach(button => {
      if (['join','calendar'].includes(button.dataset.face)) return;
      button.innerHTML = this.faceBody(button.dataset.face);
    });
  }
  updateClock() {
    const date = new Date(Date.now());
    for (const [attr,value] of [
      ['clock',time(date)], ['short-date',format(date,{day:'numeric',month:'short',year:'numeric'})],
      ['clock-seconds',calendarFormat(date,calendarTimeOptions(true))]
    ]) this.root.querySelectorAll(`[data-${attr}]`).forEach(element => { element.textContent = value; });
    this.refreshReadings();
    this.refreshJoin();
  }
  refreshJoin(force = false) {
    if (!force && Date.now() < (this.nextJoinUpdate || 0)) return;
    this.nextJoinUpdate = Date.now() + uiTiming.joinRefresh;
    const join = this.nativeBar.querySelector('[data-face=join]');
    if (!['tray','placement'].includes(this.name) && !sceneBars[this.name] && Boolean(join) !== this.joinVisible()) {
      if (this.small) { this.renderBar(); return; }
      join?.remove();
      if (!join) this.nativeBar.querySelector('.bar-trailing')?.insertAdjacentHTML('afterbegin',this.joinFace());
    } else if (join) {
      join.querySelector('small').innerHTML = this.meetingTitle() + ' · ' + (minutesUntil(this.meeting) > 0 ? label('inMinutes',{count:minutesUntil(this.meeting)}) : a('nowBar'));
    }
    this.fitBar();
  }
  refreshReadings() {
    this.flyout.querySelectorAll('[data-quota-age]').forEach(node => {
      node.textContent = quotaAge(this.sample.quota.observed[+node.dataset.quotaAge]);
    });
    this.flyout.querySelectorAll('[data-reset]').forEach(node => {
      node.innerHTML = quotaReset(this.sample.quota.resets[+node.dataset.reset]);
    });
    this.flyout.querySelectorAll('.quota-refresh').forEach((button,index) => {
      button.disabled = this.sample.quota.pending[index];
      button.lastElementChild.textContent = app(button.disabled ? 'refreshing' : 'refresh');
    });
    const agenda = this.flyout.querySelector('.calendar-agenda');
    if (agenda && Date.now() >= this.nextAgendaUpdate) {
      this.nextAgendaUpdate = Date.now() + uiTiming.agendaRefresh;
      const markup = calendarAgenda(this,new Date(Date.now()));
      if (markup !== this.agendaMarkup) { this.agendaMarkup = markup; agenda.innerHTML = markup; }
    }
  }
  fitBar() {
    const bar = this.nativeBar;
    const optional = [...bar.querySelectorAll('.bar-app')].reverse();
    for (const appButton of optional) appButton.hidden = false;
    for (const appButton of optional) {
      if (bar.scrollWidth <= bar.clientWidth) break;
      appButton.hidden = true;
    }
  }
  sampleMarkup(window,clone) {
    const title = this.windowTitle(window,true);
    const buttons = ['close','minimize','maximize'].map((action,i) =>
      `<button type="button" data-window-action="${action}" aria-label="${esc(fill(t('demo.window-'+action),{window:title}))}"><span aria-hidden="true">${['×','−','+'][i]}</span></button>`).join('');
    const titlebar = `<div class="sample-title" ${clone ? '' : 'tabindex="0"'}><span class="traffic" ${clone ? 'aria-hidden="true"' : ''}>${clone ? '<i></i><i></i><i></i>' : buttons}</span><span class="ellipsis">${esc(title)}</span></div>`;
    // v12 (brief §3): playful, Cala-themed sample content (v12.content.*). Claims map to INVENTORY V12-02.
    const c = key => esc(t('v12.content.' + key));
    const lines = widths => widths.map(width => `<i style="width:${width}%"></i>`).join('');
    if (window.app === 'terminal') return titlebar + `<pre><span>$ npm run dev</span>\n${c('terminal.ready')}\n<em>${c('terminal.comment')}</em></pre>`;
    if (window.app === 'files') return titlebar + `<div class="sample-files"><aside>${esc(t('documents'))}</aside><ul>${['files.desk','files.zones','files.weekend','dmg','files.coffee'].map(key => `<li>${icon(key === 'files.weekend' ? 'chart' : 'file')} <span class="ellipsis">${key === 'dmg' ? 'Cala.dmg' : c(key)}</span></li>`).join('')}</ul></div>`;
    if (window.app === 'browser' && window.title === 'library') return titlebar + `<div class="safari-chrome"><span>${c('safari2.url')}</span></div>
      <article class="sample-page safari-page library-page"><h4>${c('safari2.heading')}</h4>
      <div class="theme-swatches">${themes.map(id => `<span data-swatch="${id}"><b></b><small>${esc(t('theme-' + id))}</small></span>`).join('')}</div></article>`;
    if (window.app === 'browser') return titlebar + `<div class="safari-chrome"><span>${c('safari1.url')}</span></div>
      <article class="sample-page safari-page"><small>${c('safari1.kicker')}</small><h4>${c('safari1.heading')}</h4>
      <ul><li>${c('safari1.item1')}</li><li>${c('safari1.item2')}</li><li>${c('safari1.item3')}</li></ul></article>`;
    if (window.app === 'mailApp') {
      const [sender,,clock,color] = sampleMessages[0];
      return titlebar + `<div class="sample-mail"><aside><b>${icon('envelope')}<span class="ellipsis">${esc(title)}</span><em>3</em></b></aside>
        <ul>${sampleMessages.slice(0,3).map(([name,key,time],index) => `<li ${index ? '' : 'data-selected'}>${index < 3 ? '<i></i>' : ''}<b class="ellipsis">${esc(name)}</b><time>${time}</time></li>`).join('')}</ul>
        <article><header><span class="mail-avatar" style="--avatar:${color}">L</span><span class="grow"><b>${esc(sender)}</b><small>${c('mail.to')}</small></span><time>${clock}</time></header>
          <h6>${esc(mailText('mail1','subject'))}</h6><p>${esc(mailText('mail1','body'))}</p></article></div>`;
    }
    if (window.app === 'previewApp') return titlebar + `<div class="sample-preview"><aside><span data-current><b></b>${lines([80,60,70])}</span><span>${lines([75,85,55,70])}</span></aside>
      <div class="preview-sheet zones-sketch" aria-hidden="true"><i></i><i></i><i></i></div></div>`;
    return titlebar + `<div class="sample-notes"><aside><span data-selected><b>${c('notes.title')}</b><small>09:41</small></span><span><b>${c('notes.other1')}</b><small>08:15</small></span><span><b>${c('notes.other2')}</b><small>07:50</small></span></aside>
      <div class="sample-page"><h5>${c('notes.title')}</h5><ul class="note-checks">${[1,2,3,4,5].map(n => `<li>✓ ${c('notes.item' + n)}</li>`).join('')}</ul></div></div>`;
  }
  makeWindow(window,clone = false) {
    const el = document.createElement('div');
    el.className = 'sample-window';
    el.dataset.app = window.app;
    el.dataset.window = window.id;
    el.style.setProperty('--sample-color',window.color);
    el.innerHTML = this.sampleMarkup(window,clone);
    el.dataset.language = language;
    if (!clone) this.placeWindow(window,el);
    return el;
  }
  region() {
    return this.layer.getBoundingClientRect();
  }
  // Depicted-display scale s = clamp(0.42, min(screenW / 1512, screenH / 934), 1).
  depictScale() {
    const box = this.name === 'hero' ? this.region() : {width:this.root.clientWidth,height:this.root.clientHeight - 48};
    return Math.max(uiSizes.minScale,Math.min(1,box.width / uiSizes.displayW,box.height / (uiSizes.displayH - 48)));
  }
  regionBox() {
    const region = this.region(), root = this.root.getBoundingClientRect();
    return {left:region.left-root.left,top:region.top-root.top,width:region.width,height:region.height};
  }
  centerOnRegion() {
    if (this.name !== 'hero') return;
    const box = this.regionBox();
    for (const node of [this.zonePicker,this.zonesToast]) node.style.left = box.left+box.width/2+'px';
    // Below the copy band: the strip and its toast sit at the top of the screen, as in the app.
    this.zonePicker.style.top = box.top + 14 + 'px';
    this.zonesToast.style.top = box.top + 52 + 'px';
  }
  clampFrame(frame) {
    const region = this.region();
    const width = Math.min(frame.width,region.width), height = Math.min(frame.height,region.height);
    return {left:Math.max(0,Math.min(region.width-width,frame.left)),top:Math.max(0,Math.min(region.height-height,frame.top)),width,height};
  }
  windowFrame(window) {
    if (this.name !== 'hero') {
      if (this.name==='zones' && window.snapFrame) {
        const frame=this.zoneFrame(window.snapFrame);
        window.frame={...frame};
        return window.frame;
      }
      // Phones: Zones shows one wide Documents window and a strip of Notes above it (v12 fix round #12).
      if (this.name === 'zones' && this.small && !window.frame) {
        const W = this.root.clientWidth, H = this.root.clientHeight - 48, width = W - 16;
        if (window.id === 'notes') return {left:8,top:10,width,height:Math.round(H*.5)};
        const top = Math.round(H*.28);
        return {left:8,top,width,height:Math.max(120,Math.min(Math.round(width*.62),H-top-10))};
      }
      const [x,y,fraction] = window.place;
      const width = Math.min(560,this.root.clientWidth * (this.small ? Math.max(.62,fraction) : fraction));
      return window.frame || {left:Math.min(this.root.clientWidth-width-8,this.root.clientWidth*x),
        top:this.root.clientHeight*y,width,height:Math.min(width*.62,this.root.clientHeight*.59)};
    }
    const region = this.region();
    const free = window.freeFrame && (window.freeFrame = this.clampFrame(window.freeFrame));
    if (window.zoomed) return {left:0,top:0,width:region.width,height:region.height};
    if (window.snapFrame) return this.zoneFrame(window.snapFrame);
    if (free) return free;
    // v11 hero seeds: x and width as fractions of the screen, y in px from its top (brief-v11 §1.1).
    const seed = (this.small ? heroCompactPlaces : heroPlaces)[window.id] || heroPlaces.studio;
    const width = Math.min(760,region.width*seed[2]);
    const top = typeof seed[1] === 'function' ? seed[1](region) : seed[1];
    // Short screens (1280 × 720 gives 340 px) use a flatter window so Safari keeps a clear gap above the bar.
    const ratio = region.height < 420 ? .55 : .62;
    return this.clampFrame({left:region.width*seed[0],top,width,height:Math.max(80,Math.min(width*ratio,region.height-top-20))});
  }
  // A note never shows half a line: checklist items that do not fit whole are hidden, from the first one that overflows.
  clipLines(el) {
    const page = el.querySelector('.sample-page');
    if (!page) return;
    const items = [...page.querySelectorAll('li')];
    for (const item of items) item.hidden = false;
    const box = page.getBoundingClientRect(), win = el.getBoundingClientRect();
    if (!box.height || !win.height) return;
    const limit = Math.min(box.bottom,win.bottom) - 10 + .5;
    let cut = false;
    for (const item of items) { cut = cut || item.getBoundingClientRect().bottom > limit; item.hidden = cut; }
  }
  placeWindow(window,el) {
    const frame = this.windowFrame(window);
    for (const [key,value] of Object.entries(frame)) el.style[key] = value + 'px';
    if (window.app === 'notes') this.clipLines(el);
    el.style.zIndex = String(this.peekId === window.id ? 27 : window.id === this.front ? 26 : window.z);
    el.toggleAttribute('data-front',this.front === window.id);
    const zoom = el.querySelector('[data-window-action=maximize]');
    if (zoom) {
      zoom.setAttribute('aria-pressed',String(Boolean(window.zoomed)));
      zoom.setAttribute('aria-label',fill(t(window.zoomed ? 'demo.window-restore' : 'demo.window-maximize'),{window:this.windowTitle(window)}));
      zoom.firstElementChild.textContent = window.zoomed ? '−' : '+';
    }
  }
  // Hero prompt chain (brief-v11 §3): Finder → drag → clock. Each step hides once its outcome happens.
  updateHint() {
    // The Setup stage's "Drag icons" prompt also steps aside while a preview or panel is open (v12 fix round #6).
    if (this.setupPrompt !== undefined) {
      this.callout.setPrompt(!this.setupPrompt || !this.previewPanel.hidden || this.panelId ? null : {...this.setupPrompt,title:t(this.setupPrompt.titleKey)});
      return;
    }
    if (!this.hint) return;
    if (this.front === 'files' && !this.finderReached) {
      this.finderReached = true;
      clearTimeout(this.clockTimer);
      this.clockTimer = setTimeout(() => { this.clockDue = true; this.updateHint(); },8000);
    }
    if (this.dragTaught) this.clockDue = true;
    const files = this.windowNodes.get('files');
    const touring = this.root.hasAttribute('data-touring');
    let prompt = null;
    // A prompt steps aside while a preview or a panel is open, and comes back when it closes (v11 red team #2).
    const busy = !this.previewPanel.hidden || Boolean(this.panelId);
    if (touring || busy) prompt = null;
    else if (!this.finderReached) prompt = {title:phoneLayout.matches ? t('v12.tapFinder') : t('v10.finderHint'),anchor:() => this.nativeBar.querySelector('.bar-app[data-app=files]:not([hidden])')};
    else if (!this.clockDue && files && !files.hidden && this.front === 'files')
      prompt = {title:t('v10.dragHint'),anchor:() => this.windowNodes.get('files')?.querySelector('.sample-title'),glyph:icon('pointer')};
    else if (this.clockDue && !this.clockDone) prompt = {title:phoneLayout.matches ? t('v12.tapClock') : t('v11.clockPrompt'),anchor:() => this.nativeBar.querySelector('[data-face=calendar]'),glyph:icon('calendar')};
    this.root.toggleAttribute('data-low-hint',Boolean(prompt) && !this.finderReached);
    this.callout.setPrompt(prompt);
  }
  renderWindows() {
    const shown = {
      hero:sceneSeeds.hero,
      taskbar:['studio','library','notes'],switcher:['studio','files','terminal'],zones:['files','notes'],themes:['studio','library']
    }[this.name] || [];
    for (const window of this.windows) {
      const visible = (shown.includes(window.id) || window.id === this.front || window.id === this.peekId)
        && !window.closed && !window.minimized && !this.desktopOnly
        && !(this.name === 'hero' && this.small && ['notes','terminal'].includes(window.id) && window.id !== this.front && !window.restored);
      let node = this.windowNodes.get(window.id);
      if (visible && !node) {
        node = this.makeWindow(window);
        this.windowNodes.set(window.id,node);
        this.layer.append(node);
      }
      if (!node) continue;
      if (node.dataset.language !== language) {
        node.innerHTML = this.sampleMarkup(window,false);
        node.dataset.language = language;
      }
      node.hidden = !visible;
      if (visible) this.placeWindow(window,node);
    }
    this.updateHint();
  }
  refreshAppIndicators() {
    for (const button of this.nativeBar.querySelectorAll('.bar-app')) {
      const id = button.dataset.app;
      button.toggleAttribute('data-running',this.running.has(id));
      button.toggleAttribute('data-no-windows',this.running.has(id) && !this.windows.some(w => w.app === id && !w.closed));
      button.toggleAttribute('data-active',this.windows.some(w => w.app === id && w.id === this.front && !w.closed && !w.minimized));
    }
  }
  raiseWindows(windows) {
    const behind = this.windows.filter(w => !windows.includes(w)).sort((a,b) => a.z-b.z);
    [...behind,...windows].forEach((w,i) => w.z = 10+i);
  }
  bring(window) {
    if (!window || window.closed) return;
    this.raiseWindows([window]);
    window.minimized = false;
    window.restored = true;
    this.front = window.id;
    this.desktopOnly = false;
    this.closePreview();
    this.renderWindows();
    this.refreshAppIndicators();
  }
  visibleWindow(window) {
    const node = this.windowNodes.get(window.id);
    return !window.minimized && !window.closed && node && !node.hidden;
  }
  focusWindowFallback(app) {
    const icon = this.nativeBar.querySelector(`.bar-app[data-app="${app}"]:not([hidden])`);
    const next = this.windowNodes.get(this.front)?.querySelector('.sample-title');
    (icon || next || this.root).focus({preventScroll:true});
  }
  nextWindow() {
    this.front = this.windows.filter(w => this.visibleWindow(w)).sort((a,b)=>b.z-a.z)[0]?.id;
  }
  minimizeGhost(window) {
    const node = this.windowNodes.get(window.id);
    const icon = this.nativeBar.querySelector(`.bar-app[data-app="${window.app}"]:not([hidden])`);
    if (reduce.matches || !node || !icon || node.hidden) return;
    const from = node.getBoundingClientRect(), to = icon.getBoundingClientRect(), root = this.root.getBoundingClientRect();
    const ghost = this.makeWindow(window,true);
    ghost.classList.add('window-ghost');
    Object.assign(ghost.style,{left:from.left-root.left+'px',top:from.top-root.top+'px',width:from.width+'px',height:from.height+'px'});
    this.root.append(ghost);
    ghost.animate([{transform:'none',opacity:.94},{transform:`translate(${to.x+to.width/2-from.x-from.width/2}px,${to.y+to.height/2-from.y-from.height/2}px) scale(.08,.12)`,opacity:0}],
      {duration:400,easing:'cubic-bezier(.55,.02,.41,1)'}).finished.then(()=>ghost.remove(),()=>ghost.remove());
  }
  changeWindow(window,action,focus = false) {
    if (!window || window.closed || window.minimized) return;
    if (action === 'maximize') {
      window.zoomed = !window.zoomed;
      if (window.zoomed && !window.freeFrame && !window.snapFrame) {
        window.zoomed = false;
        window.freeFrame = this.windowFrame(window);
        window.zoomed = true;
      }
      this.bring(window);
      return;
    }
    if (action === 'minimize') { this.minimizeGhost(window); window.minimized = true; }
    else window.closed = true;
    if (this.front === window.id) this.nextWindow();
    this.renderWindows();
    this.refreshAppIndicators();
    if (focus) this.focusWindowFallback(window.app);
    this.announceFront();
  }
  announceFront() {
    const next = this.windows.find(w=>w.id===this.front);
    announce(next ? fill(t('v10.inFront'),{window:this.windowTitle(next)}) : t('v10.desktopVisible'));
  }
  toggleDesktop() {
    const active = this.windows.filter(w=>this.visibleWindow(w));
    if (active.length) {
      this.desktopSnapshot ??= {windows:new Set(),front:this.front};
      for (const window of active) {
        this.desktopSnapshot.windows.add(window.id);
        this.minimizeGhost(window);
        window.minimized = true;
      }
      this.front = undefined;
    } else if (this.desktopSnapshot) {
      for (const window of this.windows) if (this.desktopSnapshot.windows.has(window.id) && !window.closed) window.minimized = false;
      this.front = this.windows.find(w=>w.id===this.desktopSnapshot.front && !w.closed)?.id
        || this.windows.filter(w=>!w.closed && !w.minimized).sort((a,b)=>b.z-a.z)[0]?.id;
      this.desktopSnapshot = null;
    }
    this.closePanel(); this.closePreview(); this.renderWindows(); this.refreshAppIndicators();
    this.root.focus({preventScroll:true});
  }
  launchWindow(id) {
    const window = this.windows.find(w=>w.app===id);
    if (!window || this.launches?.has(id)) return;
    const open = () => {
      this.launches?.delete(id);
      this.running.add(id);
      window.closed = false;
      this.bring(window);
      this.announceFront();
    };
    if (this.running.has(id) || reduce.matches) { open(); return; }
    this.launches ??= new Map();
    const icon = this.nativeBar.querySelector(`.bar-app[data-app="${id}"]`);
    if (icon && !icon.hidden) {
      const ghost = document.createElement('span');
      ghost.className = 'launch-ghost';
      ghost.innerHTML = appImage(id);
      icon.append(ghost);
      ghost.animate([{transform:'scale(1)',opacity:.55},{transform:'scale(2.6)',opacity:0}],{duration:450}).finished.then(()=>ghost.remove(),()=>ghost.remove());
      icon.setAttribute('data-launching','');
    }
    this.launches.set(id,setTimeout(()=>{ icon?.removeAttribute('data-launching'); open(); },600));
  }
  barApp(id,touch = false) {
    const windows = this.windows.filter(window => window.app === id && !window.closed);
    // The preview hides before the click acts on the app (BarModule.swift:615–622).
    this.closePreview();
    if (this.name === 'hero') {
      if (!windows.length || !this.running.has(id)) { this.launchWindow(id); return; }
      const visible = windows.filter(w=>this.visibleWindow(w)).sort((a,b)=>b.z-a.z);
      if (visible.some(w=>w.id===this.front)) {
        if (visible.length === 1) this.changeWindow(visible[0],'minimize');
        else { this.raiseWindows(visible.reverse()); this.renderWindows(); }
        return;
      }
      this.bring(visible[0] || windows.find(w=>!w.minimized) || windows[0]);
      this.announceFront();
      return;
    }
    const visible = windows.filter(window => !window.minimized);
    if (visible.length === 1 && this.front === visible[0].id) {
      this.changeWindow(visible[0],'minimize');
      return;
    }
    this.bring(visible.sort((a,b)=>b.z-a.z)[0] || windows[0]);
  }
  thumbnail(window,width,heightRatio) {
    const container = document.createElement('div');
    container.className = 'window-thumb';
    container.setAttribute('aria-hidden','true');
    if (window.minimized) container.dataset.minimized = '';
    container.style.setProperty('--thumb-scale',Math.min(width/480,width*heightRatio/298));
    container.style.setProperty('--thumb-height',width*heightRatio+'px');
    container.append(this.makeWindow(window,true));
    return container;
  }
  positionPanel(panel,trigger,width,scale = 1) {
    const display = this.root.getBoundingClientRect();
    const target = trigger?.getBoundingClientRect();
    const mid = target ? target.left + target.width/2 - display.left : display.width/2;
    const inset=8;
    // The hero clamps its panels to the screen below the copy band, not to the full stage.
    const field = this.name === 'hero' ? this.regionBox() : {left:0,width:display.width};
    panel.style.left = Math.max(field.left+inset,Math.min(field.left+field.width - width*scale - inset,mid-width*scale/2)) + 'px';
  }
  preview(id) {
    const anchor = this.nativeBar.querySelector(`[data-app="${id}"]`);
    if (!anchor) return;
    clearTimeout(this.previewClose);
    this.closeMenu();
    this.closePanel();
    this.previewApp = id;
    const list = this.windows.filter(window => window.app === id && !window.closed).slice(0,6);
    const panel = this.previewPanel;
    // Preview.swift:244–245 on the depicted display, thumbnail × s; the 28 px header stays 1:1.
    const n = Math.max(1,list.length), scale = this.depictScale();
    let width = Math.min(this.previewWidth ?? uiSizes.previewWidth,Math.max(1,(uiSizes.displayW - 16) / n - 16)) * scale;
    if (this.small) width = Math.min(width,(this.root.clientWidth - 16) / n - 16);
    panel.style.setProperty('--thumb-width',width + 'px');
    panel.innerHTML = list.length ? list.map(window => `<div class="peek-card" data-peek="${window.id}" role="group" tabindex="0" aria-label="${this.windowTitle(window)}">
      <div class="peek-title">${appImage(window.app)}<span class="grow ellipsis">${this.windowTitle(window)}</span>
      <button class="peek-close" type="button" data-action="close-window" data-value="${window.id}" aria-label="${a('closeWindow')}">${icon('close')}</button></div></div>`).join('') :
      `<div class="peek-empty">${appImage(id)} ${esc(appName(id))}</div>`;
    list.forEach((window,index) => panel.children[index].append(this.thumbnail(window,width,.62)));
    panel.hidden = false;
    if (this.name === 'taskbar' && id === 'browser') this.outcome();
    this.updateHint();
    this.positionPanel(panel,anchor,list.length ? (width+16)*list.length : panel.offsetWidth);
  }
  windowTitle(window,raw = false) {
    const keys = {studio:'v12.content.safari1.title',library:'v12.content.safari2.title',console:'v12.content.terminal.title',previewDoc:'v12.content.preview.title'};
    const text = window.title === 'documents' ? t('documents') : keys[window.title] ? t(keys[window.title]) : t('v9.window.' + window.title);
    return raw ? text : esc(text);
  }
  closePreview() {
    const was = !this.previewPanel.hidden;
    this.previewApp = '';
    this.previewPanel.hidden = true;
    clearTimeout(this.previewOpen);
    clearTimeout(this.previewClose);
    clearTimeout(this.peekTimer);
    this.peek('');
    if (was) this.updateHint();
  }
  peek(id) {
    if (this.peekId === id) return;
    this.peekId = id;
    if (id && !this.root.querySelector(`.desktop-windows [data-window="${id}"]`)) this.renderWindows();
    this.root.querySelectorAll('.desktop-windows [data-window]').forEach(element => {
      const window = this.windows.find(window => window.id === element.dataset.window);
      element.style.zIndex = String(id === window.id ? 27 : window.id === this.front ? 26 : window.z);
    });
  }
  schedulePreview(id) {
    clearTimeout(this.previewOpen);
    if (!this.nativeMenu.hidden) return; // An open context menu wins over hover previews.
    // The Setup stage follows its own Preview delay slider (0–600 ms, Config previewDelay).
    if (this.previewDelay !== undefined) { this.previewOpen = setTimeout(() => this.preview(id),this.previewDelay); return; }
    this.previewOpen = setTimeout(() => this.preview(id),uiTiming.previewOpen);
  }
  delayPeek(id) {
    clearTimeout(this.peekTimer);
    this.peekTimer = setTimeout(() => this.peek(id),id ? uiTiming.peek : uiTiming.peekRestore);
  }
  closeWindow(id,wholeApp = false) {
    const target = this.windows.find(window => window.id === id);
    for (const window of this.windows) if (window === target || wholeApp && window.app === target?.app) window.closed = true;
    if (wholeApp && target) this.running.delete(target.app);
    if (target?.id === this.front) this.front = this.windows.find(window => !window.closed && !window.minimized)?.id;
    this.renderWindows();
    this.renderBar();
    this.closePreview();
  }
  openPanel(id,anchor = id,options = {}) {
    this.closePreview();
    this.closeSwitcher();
    this.closeMenu();
    if (this.hint && !this.clockDone && !this.root.hasAttribute('data-touring')) { this.clockDone = true; this.updateHint(); }
    this.panelId = id;
    this.anchor = anchor;
    this.fromMore = Boolean(options.fromMore);
    this.renderPanel();
    if (options.focus) {
      (this.flyout.querySelector('input[type=range]') || this.flyout.querySelector('button') || this.flyout).focus({preventScroll:true});
    }
  }
  renderPanel() {
    const id = this.panelId;
    if (!id) return;
    const panel = this.flyout;
    const oldScroll = this.renderedId === id ? panel.scrollTop : 0;
    this.renderedId = id;
    if (id === 'calendar' || id === 'join') {
      this.nextAgendaUpdate = Date.now() + uiTiming.agendaRefresh;
      this.agendaMarkup = calendarAgenda(this,new Date(Date.now()));
    }
    const content = id === 'more' ? this.morePanel() : (widgetPanels[id] || smallPanel)(this,id);
    if (content === undefined) return;
    const width = id === 'more' ? this.moreWidth() : id === 'system-details' ? 420 : widgetById[id][2];
    const available = this.root.clientWidth - 16;
    const wantedScale = Math.min(1,available / width);
    const zoom = wantedScale;
    panel.dataset.panel = id;
    panel.innerHTML = (this.fromMore ? `<button type="button" class="native-back" data-action="back-more">${icon('chevron')} ${a('more')}</button>` : '') + content;
    panel.style.width = width + 'px';
    panel.style.maxHeight = Math.min(id.startsWith('system') ? 640 : Infinity,Math.max(300,this.root.clientHeight - (id === 'claude-codex' ? 40 : 90)),(this.root.clientHeight - 62) / zoom) + 'px';
    // Hero: the flyout fits between the bar and the screen top, so it never reaches the CTAs; taller content scrolls.
    if (this.name === 'hero' && !this.small) panel.style.maxHeight = Math.min(parseFloat(panel.style.maxHeight),this.region().height - 6) / zoom + 'px';
    panel.style.transform = `scale(${zoom})`;
    panel.hidden = false;
    let fit = zoom;
    if (this.name === 'widgets') {
      // The widget sheet shows the whole panel, footer rows included: a tall panel is scaled down slightly (floor 0.8) instead of cut.
      panel.style.maxHeight = 'none';
      const natural = panel.scrollHeight, room = this.root.clientHeight - 62;
      fit = Math.max(.8,Math.min(zoom,room / natural));
      panel.style.maxHeight = natural * fit > room ? room / fit + 'px' : 'none';
      panel.style.transform = `scale(${fit})`;
    }
    panel.scrollTop = oldScroll;
    this.positionPanel(panel,this.nativeBar.querySelector(`[data-face="${this.anchor}"]`),width,fit);
    this.updateClock();
    this.updateHint();
  }
  moreWidth() { return (this.placement()?.columns ?? 6)*42+36; }
  morePanel() {
    const items = this.availableMore();
    return head('more') + (items.length ? `<div class="more-grid" style="--more-cols:${this.placement()?.columns ?? 6}">${items.map((item,index) => this.face(item,true,index)).join('')}</div>` :
      `<small class="subtle">${a('moreEmpty')}</small>`) + divider + row('sliders',a('chooseTray'),'','tray-navigation');
  }
  closePanel() {
    const was = Boolean(this.panelId);
    this.panelId = '';
    this.flyout.hidden = true;
    this.fromMore = false;
    if (was) this.updateHint();
  }
  rove(node) {
    this.flyout.querySelectorAll('.more-grid .tray-face').forEach(button => { button.tabIndex = button === node ? 0 : -1; });
  }
  pickFace(face,keyboard) {
    const id = face.dataset.face;
    const fromMore = Boolean(face.closest('.more-grid'));
    if (id === 'join') {
      // The capsule leaves the bar, so the callout keeps pointing at where it was.
      const rect = face.getBoundingClientRect();
      const spot = {isConnected:true,getClientRects:() => [rect],getBoundingClientRect:() => rect,querySelector:() => null};
      this.hiddenMeeting = +this.meeting;
      this.refreshJoin(true);
      this.closePanel();
      this.explain({title:t('v11.joinTitle'),body:t('v11.joinBody'),anchor:spot,glyph:icon('video')});
      return;
    }
    if (this.panelId === id && !fromMore) this.closePanel();
    else this.openPanel(id,fromMore ? 'more' : id,{fromMore,focus:keyboard});
    if (this.name === 'widgets' && widgetById[id]) updateWidget(id);
  }
  itemMenu(id,target,event,inMore) {
    const placement = inMore ? 'bar' : 'more';
    this.showMenu(event,target,[
      [inMore ? 'moveBar' : 'moveMore',() => this.placeFace(id,placement)],
      ['hide',() => this.placeFace(id,'hidden')],
      null,
      ['traySettings',openTrayPlacement]
    ]);
  }
  placeFace(id,location) {
    if (this.name === 'tray' && id === 'downloads' && location === 'bar') queueMicrotask(() => this.outcome());
    const placement=this.placement();
    if (placement) {
      placeWidget(placement,id,location);
      if (this.privatePlacement) {this.renderBar();if(this.panelId)this.renderPanel();}
      else publishPlacement();
      return;
    }
    this.moreOrder = this.moreOrder.filter(item => item !== id);
    this.added = this.added.filter(item => item !== id);
    this.movedToMore = (this.movedToMore || []).filter(item => item !== id);
    if (location === 'bar') this.added.push(id);
    else if (location === 'more') { this.moreOrder.push(id); this.movedToMore.push(id); }
    else this.hiddenFaces.push(id);
    this.renderBar();
    if (this.panelId === 'more' && !this.availableMore().length) this.closePanel();
    else if (this.panelId) this.renderPanel();
  }
  showMenu(event,anchor,entries,{child = false} = {}) {
    clearTimeout(this.previewOpen);
    if (!this.previewPanel.hidden) this.closePreview();
    this.closeMenu();
    const menu = this.nativeMenu;
    this.menuTarget = anchor;
    anchor?.setAttribute('data-menu-open','');
    menu.innerHTML = entries.map((entry,index) => !entry ? divider : entry.header ? `<div class="menu-header" role="presentation">${esc(entry.header)}</div>` :
      `<button type="button" role="menuitem" data-menu-index="${index}">${entry[3] ? icon('check') : ''}${entry[2] ? esc(entry[0]) : a(entry[0])}</button>`).join('');
    this.menuActions = entries;
    menu.hidden = false;
    const bounds = this.root.getBoundingClientRect();
    const target = anchor?.getBoundingClientRect();
    const x = event?.clientX || target?.left || bounds.left + bounds.width/2;
    const y = event?.clientY || target?.top || bounds.top + bounds.height - 48;
    menu.style.left = Math.max(8,Math.min(bounds.width-menu.offsetWidth-8,x-bounds.left+(child ? 30 : 0))) + 'px';
    menu.style.top = Math.max(8,Math.min(bounds.height-menu.offsetHeight-8,y-bounds.top-menu.offsetHeight)) + 'px';
    if (event?.type === 'keydown') menu.querySelector('button')?.focus({preventScroll:true});
  }
  closeMenu(restore = false) {
    this.nativeMenu.hidden = true;
    if (restore) this.menuTarget?.focus({preventScroll:true});
    this.menuTarget?.removeAttribute('data-menu-open');
    this.menuTarget = null;
  }
  // v12 (brief §10, 1.5.4): the app menu with Recent items, profiles, Pin/Unpin and Close all windows (BarModule.swift:833–870).
  appMenu(appButton,event) {
    const id = appButton.dataset.app;
    const windows = this.windows.filter(w => w.app === id && !w.closed);
    const recent = name => [name,() => this.openRecent(appButton,name),true];
    const entries = [];
    if (id === 'files') entries.push({header:app('recentHeader')},...['recent1','recent2','recent3'].map(key => recent(t('v12.content.' + key))),null);
    if (id === 'terminal') entries.push(['newWindowProfile',() => this.showMenu(event,appButton,['Basic','Homebrew','Pro'].map(recent),{child:true})],null);
    entries.push([this.pinned.has(id) ? 'unpin' : 'pin',() => {
      if (this.pinned.has(id)) this.pinned.delete(id); else this.pinned.add(id);
      this.renderBar();
    }]);
    if (id !== 'files') entries.push(['showInFinder',() => this.explain({title:fill(t('v11.opensTitle'),{app:'Finder'}),body:fill(t('v11.opensBody'),{app:'Finder'}),anchor:appButton})]);
    if (windows.length && this.running.has(id)) entries.push(null,['closeAllWindows',() => {
      for (const window of windows) window.closed = true;
      if (windows.some(w => w.id === this.front)) this.nextWindow();
      this.renderWindows(); this.renderBar(); this.announceFront();
    }]);
    this.showMenu(event,appButton,entries);
  }
  openRecent(appButton,name) {
    this.explain({title:fill(t('v11.opensTitle'),{app:name}),body:fill(t('v11.opensBody'),{app:name}),anchor:appButton});
    if (reduce.matches || !appButton.isConnected) return;
    const ghost = document.createElement('span');
    ghost.className = 'launch-ghost';
    ghost.innerHTML = appImage(appButton.dataset.app);
    appButton.append(ghost);
    ghost.animate([{transform:'scale(1)',opacity:.55},{transform:'scale(2.6)',opacity:0}],{duration:450}).finished.then(() => ghost.remove(),() => ghost.remove());
  }
  barMenu(event,target) {
    this.showMenu(event,target,[
      // v12: the demo never hides its bar. The item stays unchecked and explains what it does (BarSettings.swift:197).
      ['autoHide',() => this.explain({title:t('v12.autoHideTitle'),body:t('v12.autoHideBody'),anchor:pointAnchor(event,target),glyph:icon('display')}),false,false],
      ['theme',() => this.showMenu(event,target,themes.map(id => [t('theme-' + id),() => applyTheme(id),true,theme === id]),{child:true})],
      ['transparency',() => this.showMenu(event,target,['transNone','transLight','transMedium','transHigh','transVeryHigh'].map((key,i) => [key,() => setTransparency([0,18,38,58,78][i]),false,transparency === [0,18,38,58,78][i]]),{child:true})],
      null,['settings',() => this.action('external','settings')],['reportProblem',() => this.action('external','reportProblem')]
    ]);
  }
  autoHide(enabled) {
    this.nativeBar.toggleAttribute('data-autohide',enabled);
    this.nativeBar.toggleAttribute('data-bar-hidden',enabled);
    this.barEdge.hidden = !enabled;
    this.edgeInside = 0; this.edgeEngaged = false; this.edgeRevealed = false;
    if (enabled) { this.closePanel(); this.closePreview(); }
  }
  revealBar() {
    this.nativeBar.removeAttribute('data-bar-hidden');
    this.edgeRevealed = true; this.edgeInside = 0; this.edgeEngaged = false;
  }
  openSwitcher(shortcut = false,reverse = false) {
    const items = this.switchWindows();
    if (!items.length) return;
    this.closePreview();
    this.closePanel();
    this.closeMenu();
    this.switchState = {ids:items.map(item=>item.id),shortcut,query:null,index:reverse ? items.length - 1 : items.length > 1 ? 1 : 0};
    this.renderSwitcher();
    if (this.name==='switcher') document.querySelector('[data-keycap=option]')?.setAttribute('aria-pressed','true');
  }
  switchWindows(query = '') {
    const needle = query.trim().toLocaleLowerCase(language);
    const candidates = this.switchState ? this.switchState.ids.map(id => this.windows.find(window => window.id === id)).filter(Boolean) :
      [...this.windows].sort((a,b) => (b.id === this.front) - (a.id === this.front) || Number(a.minimized) - Number(b.minimized) || b.z - a.z);
    return candidates.filter(window => !window.closed && (!needle ||
      (this.windowTitle(window) + ' ' + appName(window.app)).toLocaleLowerCase(language).includes(needle)))
      .slice(0,20);
  }
  renderSwitcher(cap = Infinity) {
    const state = this.switchState;
    if (!state) return;
    const items = this.switchWindows(state.query || '');
    const n = Math.max(1,items.length);
    // In the hero the switcher is centred on the window region, never over the copy column.
    const field = this.name === 'hero' ? this.regionBox() : {left:0,top:0,width:this.root.clientWidth,height:this.root.clientHeight};
    // While the keycap HUD shows, the switcher centres in the screen above it (brief-v11 §5).
    if (this.name === 'hero' && this.hudBand) field.height = Math.max(160,field.height - this.hudBand);
    // The Option + Tab chapter keeps its keycaps in the stage: the switcher centres above them.
    if (this.name === 'switcher') {
      const keys = this.root.parentElement.querySelector('.switch-keys');
      field.height = Math.max(160,field.height - 48 - (keys ? keys.offsetHeight + 20 + 16 : 0));
    }
    // Switcher.swift:68–80 on the depicted display, card and thumbnail × s. On a phone the depicted screen is
    // narrower than 1512 (its width ÷ s), and the app's own layout then picks fewer columns.
    const scale = this.depictScale();
    const layout = switcherLayout(n,Math.min(uiSizes.displayW,field.width / scale));
    const cols = layout.cols;
    let width = layout.width * scale;
    // Never wider than the scene allows (8 px inset on each side).
    width = Math.max(60,Math.min(width,cap,(field.width - 16 - (cols - 1) * 8) / cols - 16));
    const panel = this.switcher;
    if (this.name === 'hero') Object.assign(panel.style,{left:field.left+field.width/2+'px',top:field.top+field.height/2+'px'});
    else if (this.name === 'switcher') panel.style.top = field.height / 2 + 'px';
    panel.style.setProperty('--columns',cols);
    panel.style.setProperty('--thumb-width',width + 'px');
    panel.innerHTML = `<div class="switch-grid" role="listbox" aria-label="${esc(t('switcherTitle'))}">${items.map((item,i) =>
      `<button type="button" class="switch-card" role="option" tabindex="-1" aria-selected="${state.index === i}" data-action="switch" data-value="${item.id}">
        <span class="switch-title">${appImage(item.app)}<span class="ellipsis">${this.windowTitle(item)}</span></span></button>`).join('')}</div>
      <div class="switch-footer" aria-live="polite">${state.query === null ? a('switchHint') :
        `${icon('search')}<strong>${state.query ? esc(state.query) : a('typeSearch')}</strong>${items.length ? '' : ' · ' + a('noMatches')}`}</div>`;
    items.forEach((window,i) => panel.firstElementChild.children[i].append(this.thumbnail(window,width,.625)));
    panel.hidden = false;
    // Like SwitcherLayout's byH: on a short screen the cards shrink until the grid fits above the bar (and the keycaps).
    const avail = field.height - 16, rows = Math.ceil(n / cols);
    if (cap === Infinity && panel.offsetHeight > avail) this.renderSwitcher(Math.max(60,width - (panel.offsetHeight - avail) / (rows * .625)));
  }
  query(value,focus = false) {
    if (!this.switchState) this.openSwitcher();
    if (!this.switchState) return;
    this.switchState.query = value;
    this.switchState.index = 0;
    this.switchInput.value = value || '';
    this.switchInput.hidden = value === null;
    this.renderSwitcher();
    if (focus) this.switchInput.focus({preventScroll:true});
  }
  closeSwitcher() {
    if (this.name==='switcher') document.querySelector('[data-keycap=option]')?.setAttribute('aria-pressed','false');
    this.switchState = null;
    this.switcher.hidden = true;
    this.switchInput.hidden = true;
  }
  commitSwitcher(id) {
    if (!this.switchState) return;
    const active = id ? this.windows.find(window => window.id === id) : this.switchWindows(this.switchState.query || '')[this.switchState.index];
    if (active) this.bring(active);
    if (this.name === 'switcher') this.outcome();
    this.closeSwitcher();
    if (document.activeElement === this.switchInput) this.root.focus({preventScroll:true});
  }
  switchKey(event) {
    const state = this.switchState;
    const key = event.key;
    const physical = event.altKey && /^Key[A-Z]$/.test(event.code) ? event.code.slice(3).toLowerCase() :
      event.altKey && /^Digit[0-9]$/.test(event.code) ? event.code.slice(5) : key;
    const items = this.switchWindows(state.query || '');
    if (key === 'Escape') {
      if (state.query !== null) { this.query(null); this.root.focus({preventScroll:true}); }
      else this.closeSwitcher();
    } else if (key === 'Enter') this.commitSwitcher();
    else if (key === 'Tab' || ['ArrowLeft','ArrowRight','ArrowUp','ArrowDown'].includes(key)) {
      if (items.length) {
        const delta = (key === 'Tab' && event.shiftKey || key === 'ArrowLeft' || key === 'ArrowUp') ? -1 : 1;
        state.index = (state.index + delta + items.length) % items.length;
        this.renderSwitcher();
      }
    } else if (state.query === null && (key === '/' || event.code === 'Slash')) this.query('',true);
    else if (state.query !== null && (key === 'Backspace' || event.altKey && /^[\p{L}\p{N} ]$/u.test(physical))) {
      const query = key === 'Backspace' ? state.query.slice(0,-1) : state.query + physical;
      this.query(query || null,Boolean(query));
      if (!query) this.root.focus({preventScroll:true});
    }
    else if (state.query === null && ['w','q','m'].includes(physical.toLowerCase())) {
      const item = items[state.index];
      if (item && physical.toLowerCase() === 'm') { item.minimized = !item.minimized; this.renderWindows(); this.renderBar(); }
      else if (item) this.closeWindow(item.id,physical.toLowerCase() === 'q');
      const count = this.switchWindows().length;
      if (!count) this.closeSwitcher();
      else { state.index = Math.min(state.index,count - 1); this.renderSwitcher(); }
    } else if (state.query === null && /^[\p{L}\p{N} ]$/u.test(physical) && !event.metaKey && !event.ctrlKey) this.query(physical,true);
    else return false;
    event.preventDefault();
    return true;
  }
  showZones(index = this.zoneLayout, target = null) {
    const changed = index !== this.zoneLayout;
    if (changed) { this.zonePoint = null; this.zoneSpan = null; this.spanOrigin = null; }
    this.zoneLayout = index;
    this.zoneTarget = target;
    this.zoneOverlay.hidden = false;
    this.zonePicker.hidden = false;
    this.centerOnRegion();
    // The drop target matters now: a prompt steps aside while the overlay is up.
    if (this.callout?.prompt && !this.callout.message) this.callout.node.style.visibility = 'hidden';
    this.paintZones(changed);
    if (!this.zonePicker.hasAttribute('data-expanded')) this.collapsePicker();
  }
  zoneDomain() {
    if (this.name === 'hero') return this.region();
    const box = this.root.getBoundingClientRect();
    return {left:box.left,top:box.top,width:box.width,height:box.height-48};
  }
  zoneFrame([x,y,w,h]) {
    const {width,height} = this.zoneDomain();
    const inset = (edge,boundary) => Math.abs(edge-boundary) < .5 ? 8 : 4;
    const left = inset(x*width,0), right = inset((x+w)*width,width);
    const top = inset(y*height,0), bottom = inset((y+h)*height,height);
    const horizontal = Math.min(1,Math.max(0,w*width-40)/(left+right));
    const vertical = Math.min(1,Math.max(0,h*height-40)/(top+bottom));
    return {left:x*width+left*horizontal,top:y*height+top*vertical,
      width:w*width-(left+right)*horizontal,height:h*height-(top+bottom)*vertical};
  }
  zoneRects() {
    return layouts[this.zoneLayout][1].map(rect => this.zoneFrame(rect));
  }
  paintZones(changed = false) {
    if (changed && this.zoneOverlay.children.length && !reduce.matches) {
      const old = this.zoneOverlay.cloneNode(true);
      old.classList.add('zone-retiring');
      this.zoneOverlay.before(old);
      old.animate([{opacity:1},{opacity:0}],{duration:uiTiming.zoneSwap}).onfinish = () => old.remove();
    }
    if (changed || !this.zoneOverlay.querySelector('.zone-cell')) {
      this.zoneOverlay.innerHTML = this.zoneRects().map(() => '<div class="zone-cell"></div>').join('') + '<div class="zone-mark" hidden></div>';
      if (changed) {
        this.zoneOverlay.setAttribute('data-swap','');
        setTimeout(() => this.zoneOverlay.removeAttribute('data-swap'),uiTiming.zoneSwap);
      }
    }
    const rects = this.zoneRects();
    const place = (element,rect) => Object.assign(element.style,{
      left:rect.left+1.5+'px',top:rect.top+1.5+'px',width:rect.width-3+'px',height:rect.height-3+'px'
    });
    this.zoneOverlay.querySelectorAll('.zone-cell').forEach((element,i) => {
      place(element,rects[i]);
      element.toggleAttribute('data-span',this.zoneSpan?.includes(i) || false);
    });
    this.zoneOverlay.toggleAttribute('data-choosing',Boolean(this.zoneChoosing));
    this.zoneOverlay.querySelectorAll('.zone-cell').forEach((cell,i)=>{
      if (this.zoneChoosing) {
        cell.dataset.zoneTarget=i;
        cell.setAttribute('role','button');
        cell.setAttribute('aria-label',fill(t('v10.zoneNumber'),{index:i+1}));
      } else {
        delete cell.dataset.zoneTarget;
        cell.removeAttribute('role');cell.removeAttribute('aria-label');
      }
    });
    const mark = this.zoneOverlay.querySelector('.zone-mark');
    mark.hidden = this.zoneTarget === null;
    if (!mark.hidden) place(mark,this.spanRect() || rects[this.zoneTarget]);
  }
  spanRect() {
    return this.zoneSpan ? this.zoneFrame(this.zoneBounds) : null;
  }
  expandPicker() {
    if (this.zonePicker.hasAttribute('data-expanded')) return;
    const width = this.root.clientWidth - 48;
    const maxTiles = Math.min(layouts.length,Math.max(1,Math.floor((width - 10) / (88 * .6 + 6))));
    const start = Math.max(0,Math.min(layouts.length-maxTiles,this.zoneLayout-Math.floor(maxTiles/2)));
    const scale = Math.min(1,(width - 16 - (maxTiles-1)*6)/(maxTiles*88));
    this.zonePicker.style.setProperty('--tile-width',88*scale + 'px');
    this.zonePicker.style.setProperty('--tile-height',74*scale + 'px');
    this.zonePicker.style.setProperty('--picture-height',50*scale + 'px');
    this.zonePicker.setAttribute('data-expanded','');
    this.zonePicker.innerHTML = layouts.slice(start,start+maxTiles).map(([key],p) =>
      `<button type="button" class="zone-option" data-action="layout" data-value="${p+start}" aria-current="${p+start === this.zoneLayout}">
        ${layoutIcon(p+start)}<span class="ellipsis">${a('zone.'+key)}</span></button>`).join('');
  }
  collapsePicker() {
    clearTimeout(this.dwell);
    this.zonePicker.removeAttribute('data-expanded');
    this.zonePicker.innerHTML = `<button type="button" class="zone-pill" data-action="expand-layouts">${layoutIcon(this.zoneLayout)}<span class="ellipsis">
      <strong>${a('zone.'+layouts[this.zoneLayout][0])}</strong><span class="subtle">${a('changeLayout')}</span></span>${icon('chevron')}</button>`;
  }
  chooseLayout(index) {
    if (this.zoneLayout === index) return;
    this.showZones(index,null);
    this.zonePicker.querySelectorAll('.zone-option').forEach(button => button.setAttribute('aria-current',String(+button.dataset.value === index)));
    this.zonesToast.textContent = app('zone.'+layouts[index][0]);
    this.zonesToast.hidden = false;
    clearTimeout(this.toastTimer);
    this.toastTimer = setTimeout(() => { this.zonesToast.hidden = true; },uiTiming.zoneToast);
  }
  pickZone(x,y,spanning) {
    this.zonePoint = [x,y];
    const rect = this.zoneDomain();
    const px = (x-rect.left)/rect.width, py = (y-rect.top)/rect.height;
    const zones = layouts[this.zoneLayout][1];
    const next = zones.findIndex(([left,top,w,h]) => px >= left && px < left+w && py >= top && py < top+h);
    const chosen = next < 0 ? null : next;
    const previousSpan = this.zoneSpan?.join();
    this.zoneSpan = null;
    if (!spanning) this.spanOrigin = null;
    else if (chosen !== null) {
      this.spanOrigin ??= chosen;
      if (this.spanOrigin !== chosen) {
        const {bounds,members} = connectedSpan(zones,this.spanOrigin,chosen);
        this.zoneBounds = bounds;
        this.zoneSpan = members;
      }
    }
    if (chosen !== this.zoneTarget || previousSpan !== this.zoneSpan?.join()) {
      this.zoneTarget = chosen;
      this.paintZones();
    }
  }
  snap(window) {
    if (!window || this.zoneTarget === null) return this.hideZones();
    const zone = this.zoneSpan ? this.zoneBounds : layouts[this.zoneLayout][1][this.zoneTarget];
    const frame = this.zoneFrame(zone);
    this.hideZones();
    const commit = () => {
      if (this.name === 'hero') { window.snapFrame = zone; window.zoomed = false; }
      else { window.snapFrame = zone; window.frame = {...frame}; }
      this.bring(window);
      if (this.name === 'zones' && window.id === 'files') this.outcome();
    };
    if (reduce.matches) commit();
    else setTimeout(commit,uiTiming.zoneSnap);
  }
  hideZones() {
    if (this.callout) this.callout.node.style.visibility = '';
    this.zonePoint = null;
    this.zoneOverlay.hidden = true;
    this.zoneChoosing = false;
    this.zonePicker.hidden = true;
    this.zoneOverlay.replaceChildren();
    this.zoneSpan = null;
    this.spanOrigin = null;
    this.zoneTarget = null;
    this.collapsePicker();
  }
  over(event) {
    const enter = selector => {
      const node = event.target.closest(selector);
      return node && !node.contains(event.relatedTarget) ? node : null;
    };
    if (event.pointerType === 'touch' || this.drag || this.guideRunning) return;
    const bar = enter('.native-bar,.preview-panel');
    if (bar) { clearTimeout(this.previewClose); clearTimeout(this.hideTimer); }
    if (enter('.native-bar')) this.enteredBarAt = performance.now();
    const icon = enter('.bar-app');
    // v11: every bar with app icons shows window previews on hover, as the app does (BarModule.swift:565–571).
    if (icon) this.schedulePreview(icon.dataset.app);
    const card = enter('.peek-card');
    if (card) {
      const window = this.windows.find(window => window.id === card.dataset.peek);
      if (window && !window.minimized) this.delayPeek(window.id);
    }
    if (enter('.bar-edge') && this.nativeBar.hasAttribute('data-bar-hidden')) {
      if (event.buttons) this.disarmEdge();
      else if (!this.edgeDisarmed) {
        this.edgeEntry = {x:event.clientX,started:null,last:null,down:0,along:0};
        clearTimeout(this.edgeTimer);
        this.edgeTimer = setTimeout(() => this.revealBar(),uiTiming.edgeDwell);
      }
    }
    if (enter('.zone-pill')) this.expandPicker();
    const option = enter('.zone-option');
    if (option) this.startDwell(option);
  }
  startDwell(option) {
    clearTimeout(this.dwell);
    this.zonePicker.querySelectorAll('[data-dwelling]').forEach(item => {
      item.removeAttribute('data-dwelling');
      item.querySelector('.dwell-ring')?.remove();
    });
    option.setAttribute('data-dwelling','');
    if (+option.dataset.value !== this.zoneLayout) {
      option.insertAdjacentHTML('beforeend','<svg class="dwell-ring" viewBox="0 0 18 18" aria-hidden="true"><circle cx="9" cy="9" r="7" fill="none" stroke="currentColor" opacity=".3"/><circle cx="9" cy="9" r="7" fill="none" transform="rotate(-90 9 9)"/></svg>');
      this.dwell = setTimeout(() => this.chooseLayout(+option.dataset.value),uiTiming.zoneDwell);
    }
  }
  out(event) {
    const leave = selector => {
      const node = event.target.closest(selector);
      return node && !node.contains(event.relatedTarget) ? node : null;
    };
    if (leave('.bar-app')) {
      clearTimeout(this.previewOpen);
      // Leaving the icon starts the 0.3 s close, unless the pointer goes into the preview or onto another app.
      if (this.previewApp && !event.relatedTarget?.closest?.('.preview-panel,.bar-app')) {
        clearTimeout(this.previewClose);
        this.previewClose = setTimeout(() => this.closePreview(),uiTiming.previewClose);
      }
    }
    if (leave('.peek-card')) this.delayPeek('');
    if (leave('.native-bar,.preview-panel') && !event.relatedTarget?.closest?.('.native-bar,.preview-panel')) {
      clearTimeout(this.previewClose);
      this.previewClose = setTimeout(() => this.closePreview(),uiTiming.previewClose);
      if (this.nativeBar.hasAttribute('data-autohide') && !this.panelId) {
        if (this.enteredBarAt) this.edgeInside += performance.now()-this.enteredBarAt;
        this.enteredBarAt = null;
        this.hideTimer = setTimeout(() => this.nativeBar.setAttribute('data-bar-hidden',''),
          !this.edgeRevealed || this.edgeEngaged || this.edgeInside >= uiTiming.engage ? uiTiming.hide : uiTiming.quickHide);
      }
    }
    if (leave('.bar-edge')) { clearTimeout(this.edgeTimer); this.edgeEntry = null; this.edgeDisarmed = false; }
    const option = leave('.zone-option');
    if (option) { clearTimeout(this.dwell); option.removeAttribute('data-dwelling'); option.querySelector('.dwell-ring')?.remove(); }
    if (leave('.zone-picker')) this.collapsePicker();
  }
  disarmEdge() {
    this.edgeDisarmed = true;
    clearTimeout(this.edgeTimer);
    this.edgeEntry = null;
  }
  down(event) {
    // WebKit's click is a MouseEvent without pointerType; remember the gesture's pointer for the click that follows.
    this.lastPointerType = event.pointerType;
    this.lastPointerAt = performance.now();
    // A new gesture: a long-press that suppressed its own click must not swallow this one.
    if (!this.drag) this.suppress = false;
    if (event.target.closest('.bar-edge')) this.disarmEdge();
    if (event.button !== 0) return;
    if (event.target.closest('.native-bar')) this.edgeEngaged = true;
    if (this.name === 'hero') {
      const node = event.target.closest('.desktop-windows .sample-window');
      const title = event.target.closest('.sample-title');
      if (node && !event.target.closest('[data-window-action]')) {
        const model = this.windows.find(window => window.id === node.dataset.window);
        this.bring(model);
        if (title) {
          this.drag = {node,model,window:true,hero:true,id:event.pointerId,x:event.clientX,y:event.clientY,initialFrame:this.windowFrame(model)};
          capturePointer(title,event.pointerId);
        }
        return;
      }
    }
    const bar = event.target.closest('.bar-app');
    const face = event.target.closest('.tray-face:not([data-face=calendar],[data-face=more],[data-face=join])');
    const grid = face?.closest('.more-grid');
    const title = this.name === 'zones' ? event.target.closest('.desktop-windows .sample-title') : null;
    if (bar || face || title) this.drag = {
      node:bar || face || title.closest('.sample-window'), bar:Boolean(bar), grid:Boolean(grid), tray:Boolean(face && !grid), window:Boolean(title),
      x:event.clientX,y:event.clientY,id:event.pointerId,button:event.target,startAt:Date.now()
    };
    // v12 touch model (brief §2): long-press an app 450 ms for its preview (the phone's hover); keep holding 600 ms more for its menu.
    if (event.pointerType === 'touch' && bar) {
      clearTimeout(this.menuPress);
      this.longPress = setTimeout(() => {
        this.suppress = true;
        if (this.drag) this.drag.held = true;
        this.preview(bar.dataset.app);
        this.menuPress = setTimeout(() => { this.closePreview(); this.appMenu(bar,null); },600);
      },450);
    }
    if (event.pointerType === 'touch' && face) this.longPress = setTimeout(() => {
      this.suppress = true;
      this.itemMenu(face.dataset.face,face,event,Boolean(grid));
    },500);
  }
  move(event) {
    const drag = this.drag;
    if (event.target.closest('.bar-edge') && this.edgeEntry && !event.buttons) {
      const edge = this.edgeEntry;
      const now = performance.now();
      if (edge.last == null || now-edge.last > uiTiming.edgeGap) { edge.started = now; edge.down = 0; edge.along = 0; }
      edge.last = now;
      edge.down += Math.min(uiTiming.edgeStep,Math.max(0,event.movementY));
      edge.along += Math.abs(event.movementX);
      if (Math.atan2(edge.along,edge.down)*180/Math.PI > uiTiming.edgeAngle) { edge.started = now; edge.down = 0; edge.along = 0; }
      if (now-edge.started >= uiTiming.edgePush && edge.down >= uiTiming.edgeTravel) this.revealBar();
      if (Math.abs(event.clientX-edge.x) > uiTiming.edgeAnchor) { clearTimeout(this.edgeTimer); this.edgeTimer = setTimeout(() => this.revealBar(),uiTiming.edgeDwell); edge.x = event.clientX; }
    }
    if (!drag || event.pointerId !== drag.id) return;
    const dx = event.clientX - drag.x, dy = event.clientY - drag.y;
    if (!drag.started && Math.hypot(dx,dy) >= (drag.grid ? 3 : 5)) {
      clearTimeout(this.longPress);
      clearTimeout(this.menuPress);
      this.closePreview();
      this.closeMenu();
      drag.started = true;
      if (!drag.hero) capturePointer(drag.node,event.pointerId);
      drag.node.setAttribute('data-lift','');
      drag.rect = drag.node.getBoundingClientRect();
      drag.before = drag.node.getBoundingClientRect();
      drag.scale = drag.grid ? drag.rect.width / 42 : 1;
      if (drag.window) {
        drag.model = this.windows.find(window => window.id === drag.node.dataset.window);
        drag.node.style.zIndex = 27;
      }
    }
    if (!drag.started) return;
    if (drag.hero) {
      drag.model.zoomed = false;
      drag.model.snapFrame = null;
      drag.model.freeFrame = this.clampFrame({...drag.initialFrame,left:drag.initialFrame.left+dx,top:drag.initialFrame.top+dy});
      this.placeWindow(drag.model,drag.node);
      if (Math.hypot(dx,dy) >= 24) { this.dragTaught = true; this.updateHint(); }
      if (event.shiftKey || drag.right) {
        if (this.zoneOverlay.hidden) this.showZones(this.zoneLayout,null);
        this.pickZone(event.clientX,event.clientY,event.metaKey);
      } else if (!this.zoneOverlay.hidden) this.hideZones();
      return;
    }
    if (drag.window) {
      drag.node.style.translate = `${dx}px ${dy}px`;
      if ((event.shiftKey || drag.right) && this.zoneOverlay.hidden) this.showZones(this.zoneLayout,null);
      if (!event.shiftKey && !drag.right && !this.zoneOverlay.hidden) this.hideZones();
      if (!this.zoneOverlay.hidden) {
        const hit = document.elementFromPoint(event.clientX,event.clientY);
        if (hit?.closest('.zone-pill')) this.expandPicker();
        const option = hit?.closest('.zone-option');
        if (option && option !== drag.zoneOption) {
          drag.zoneOption?.querySelector('.dwell-ring')?.remove();
          this.startDwell(option);
        }
        if (!option && drag.zoneOption) { clearTimeout(this.dwell); drag.zoneOption.removeAttribute('data-dwelling'); drag.zoneOption.querySelector('.dwell-ring')?.remove(); }
        drag.zoneOption = option;
        if (!hit?.closest('.zone-picker') && this.zonePicker.hasAttribute('data-expanded')) this.collapsePicker();
        if (hit?.closest('.zone-picker[data-expanded]')) { this.zonePoint = null; this.zoneTarget = null; this.zoneSpan = null; this.paintZones(); }
        else this.pickZone(event.clientX,event.clientY,event.metaKey);
      }
      return;
    }
    const group = drag.node.parentElement;
    const peers = [...group.children].filter(node => node !== drag.node && node.matches(drag.grid || drag.tray ? '.tray-face:not([data-face=calendar],[data-face=more],[data-face=join])' : '.bar-app'));
    const target = peers.find(node => {
      const rect = node.getBoundingClientRect();
      return event.clientX >= rect.left && event.clientX <= rect.right && event.clientY >= rect.top && event.clientY <= rect.bottom;
    });
    if (target) {
      const oldRects = peers.map(node => node.getBoundingClientRect());
      const insertAfter = [...group.children].indexOf(target) > [...group.children].indexOf(drag.node);
      target.insertAdjacentElement(insertAfter ? 'afterend' : 'beforebegin',drag.node);
      if (!drag.node.hasPointerCapture(event.pointerId)) capturePointer(drag.node,event.pointerId);
      if (!reduce.matches) peers.forEach((node,index) => {
        const rect = node.getBoundingClientRect();
        node.animate([{transform:`translate(${(oldRects[index].left-rect.left)/drag.scale}px,${(oldRects[index].top-rect.top)/drag.scale}px)`},{transform:'none'}],
          {duration:drag.grid ? uiTiming.moreReflow : uiTiming.barReflow,easing:drag.grid ? 'ease-out' : 'ease-in-out'});
      });
    }
    drag.node.style.translate = 'none';
    const baseline = drag.node.getBoundingClientRect();
    drag.node.style.translate = `${(drag.rect.left+dx-baseline.left)/drag.scale}px ${drag.grid ? (drag.rect.top+dy-baseline.top)/drag.scale : 0}px`;
  }
  up(event,cancel = false) {
    clearTimeout(this.longPress);
    clearTimeout(this.menuPress);
    const drag = this.drag;
    this.drag = null;
    if (!drag?.started) return;
    this.suppress = true;
    setTimeout(() => { this.suppress = false; },0);
    if (drag.window || reduce.matches) drag.node.removeAttribute('data-lift');
    else setTimeout(() => drag.node.removeAttribute('data-lift'),drag.grid ? uiTiming.moreReflow : uiTiming.retire);
    if (drag.hero) {
      if (!cancel && !this.zoneOverlay.hidden && this.zoneTarget !== null) this.snap(drag.model);
      else this.hideZones();
      return;
    }
    if (drag.window) {
      const picker = document.elementFromPoint(event.clientX,event.clientY)?.closest('.zone-picker[data-expanded]');
      if (!cancel && !picker && !this.zoneOverlay.hidden && this.zoneTarget !== null) this.snap(drag.model);
      else {
        this.hideZones();
        const box = this.root.getBoundingClientRect();
        drag.model.snapFrame = null;
        drag.model.frame = {left:Math.max(0,Math.min(box.width-60,drag.rect.left-box.left+event.clientX-drag.x)),
          top:Math.max(0,Math.min(box.height-76,drag.rect.top-box.top+event.clientY-drag.y)),width:drag.rect.width,height:drag.rect.height};
        this.bring(drag.model);
      }
      drag.node.style.translate = '';
      return;
    }
    if (!reduce.matches) drag.node.animate([{translate:drag.node.style.translate},{translate:'none'}],{duration:drag.grid ? uiTiming.moreReflow : uiTiming.settle,easing:'ease-out'});
    drag.node.style.translate = '';
    if (drag.grid || drag.tray) this.saveFaceOrder(drag.node,drag.grid?'more':'bar');
    else {
      this.saveAppOrder();
    }
  }
  saveFaceOrder(node,group) {
    const ids=[...node.parentElement.children].map(button=>button.dataset.face).filter(id=>widgetById[id] && !['calendar','join'].includes(id));
    const placement=this.placement();
    if(placement){placement[group]=[...ids,...placement[group].filter(id=>!ids.includes(id))];if(!this.privatePlacement)persistPlacement();}
    else if(group==='more')this.moreOrder=ids;
    else this.faceOrder=ids;
  }
  saveAppOrder() {
    const visible = [...this.nativeBar.querySelectorAll('.bar-app')].map(button => button.dataset.app);
    this.order = [...visible,...this.order.filter(id => !visible.includes(id))];
  }
  context(event) {
    if (this.drag?.window && this.drag.started) {
      event.preventDefault();
      this.drag.right = !this.drag.right;
      if (this.drag.right) this.showZones(this.zoneLayout,null);
      else this.hideZones();
      return;
    }
    const appButton = event.target.closest('.bar-app');
    if (appButton) {
      event.preventDefault();
      this.appMenu(appButton,event);
      return;
    }
    const join = event.target.closest('[data-face=join]');
    if (join) {
      event.preventDefault();
      this.showMenu(event,join,[['hideMeeting',() => { this.hiddenMeeting = +this.meeting; this.refreshJoin(true); }],null,['calendarSettings',() => this.action('external','calendarSettings')]]);
      return;
    }
    const face = event.target.closest('.tray-face:not([data-face=more],[data-face=calendar],[data-face=join])');
    const bar = event.target.closest('.native-bar');
    if (face) {
      event.preventDefault();
      this.itemMenu(face.dataset.face,face,event,Boolean(face.closest('.more-grid')));
    } else if (bar && !event.target.closest('button')) {
      event.preventDefault();
      this.barMenu(event,bar);
    }
  }
  key(event) {
    if (event.target.closest('.trash-dialog')) return;
    const key = event.key;
    if (this.name === 'taskbar') {
      const icon = event.target.closest('.bar-app');
      if (icon && key === 'ArrowDown' && !event.altKey) { event.preventDefault(); this.preview(icon.dataset.app); this.previewPanel.querySelector('.peek-card')?.focus({preventScroll:true}); return; }
      if (icon && event.altKey && ['ArrowLeft','ArrowRight'].includes(key)) {
        event.preventDefault();
        const peer=key==='ArrowLeft' ? icon.previousElementSibling : icon.nextElementSibling;
        if(peer?.matches('.bar-app')) {
          peer.insertAdjacentElement(key==='ArrowLeft'?'beforebegin':'afterend',icon);
          this.saveAppOrder();
          icon.focus({preventScroll:true});
        }
        return;
      }
    }
    if (this.name === 'zones') {
      if(key==='Escape'&&!this.zoneOverlay.hidden){event.preventDefault();this.hideZones();return;}
      const title=event.target.closest('[data-window=files] .sample-title');
      if(title&&['Enter','ArrowLeft','ArrowRight','ArrowUp','ArrowDown'].includes(key)){
        const model=this.windows.find(w=>w.id==='files');
        event.preventDefault();
        if(this.zoneOverlay.hidden) {this.zoneChoosing=true;this.showZones(this.zoneLayout,0);}
        else if(key==='Enter')this.snap(model);
        else {
          const length=layouts[this.zoneLayout][1].length;
          this.zoneTarget=((this.zoneTarget ?? 0)+(key==='ArrowLeft'||key==='ArrowUp'?-1:1)+length)%length;
          this.paintZones();
        }
        return;
      }
    }
    if (this.panelId === 'tasks' && this.flyout.contains(event.target)) {
      if (event.metaKey && key.toLowerCase() === 'n') { event.preventDefault(); this.action('task-add'); return; }
      if (key === 'Escape' && (this.sample.taskAdding || this.sample.taskEditing !== null)) {
        event.preventDefault(); this.action('task-cancel'); return;
      }
    }
    if (this.drag?.window && this.drag.started && key === 'Shift') this.showZones(this.zoneLayout,null);
    if (key === 'Escape' && !this.nativeMenu.hidden) { this.closeMenu(true); event.preventDefault(); return; }
    if (this.switchState && this.switchKey(event)) return;
    if (event.target.matches('[data-peek]') && ['Enter',' '].includes(key)) {
      event.preventDefault();
      this.bring(this.windows.find(window => window.id === event.target.dataset.peek));
      return;
    }
    const face = event.target.closest('.tray-face');
    const grid = face?.closest('.more-grid');
    if (face && (key === 'ContextMenu' || key === 'F10' && event.shiftKey) && !['more','calendar','join'].includes(face.dataset.face)) {
      this.itemMenu(face.dataset.face,face,event,Boolean(grid));
      event.preventDefault();
      return;
    }
    if (grid && ['ArrowLeft','ArrowRight','ArrowUp','ArrowDown'].includes(key)) {
      const buttons = [...grid.children];
      const index = buttons.indexOf(face);
      const columns = this.placement()?.columns || 6;
      const offset = {ArrowLeft:-1,ArrowRight:1,ArrowUp:-columns,ArrowDown:columns}[key];
      const next = buttons[Math.max(0,Math.min(buttons.length-1,index+offset))];
      if (event.altKey && next !== face) {
        next.insertAdjacentElement(offset < 0 ? 'beforebegin' : 'afterend',face);
        this.saveFaceOrder(face,'more');
        face.focus({preventScroll:true});
      } else next.focus({preventScroll:true});
      event.preventDefault();
      return;
    }
    if (event.target.closest('.native-menu') && ['ArrowUp','ArrowDown'].includes(key)) {
      const items = [...this.nativeMenu.querySelectorAll('button')];
      items[(items.indexOf(event.target) + (key === 'ArrowDown' ? 1 : items.length - 1)) % items.length].focus({preventScroll:true});
      event.preventDefault();
    } else if (key === 'Tab' && event.altKey && ['hero','switcher','taskbar'].includes(this.name)) {
      event.preventDefault();
      this.openSwitcher(true,event.shiftKey);
    } else if (key === 'Escape') {
      if (this.previewApp) { event.preventDefault(); this.closePreview(); }
      else if (this.panelId) {
        event.preventDefault();
        const anchor = this.anchor;
        this.closePanel();
        if (this.name === 'widgets') document.querySelector('[role=tab][aria-selected=true]')?.focus({preventScroll:true});
        else this.nativeBar.querySelector(`[data-face="${anchor}"]`)?.focus({preventScroll:true});
      }
    }
  }
  input(event) {
    if (event.target === this.switchInput) {
      if (event.target.value === '') { this.query(null); this.root.focus({preventScroll:true}); }
      else this.query(event.target.value);
    }
    const key = event.target.dataset.range;
    if (key) {
      this.sample[key === 'sound' ? 'volume' : key] = +event.target.value;
      event.target.style.setProperty('--fill',event.target.value + '%');
      this.updateFaces();
    }
  }
  // A click comes from a finger when its gesture started with a touch pointer (WebKit reports such clicks as mouse).
  touchClick(event) {
    return Boolean(event.detail) && (event.pointerType === 'touch' || this.lastPointerType === 'touch' && performance.now() - this.lastPointerAt < 1000);
  }
  click(event) {
    if (event.target.closest('.trash-dialog')) return;
    // Any click on the bar outside an app icon closes the preview (the icon applies its own click model).
    if (this.previewApp && event.target.closest('.native-bar') && !event.target.closest('.bar-app')) this.closePreview();
    if (this.suppress) { this.suppress = false; return; }
    const zone = event.target.closest('[data-zone-target]');
    if (zone) {
      this.zoneTarget=+zone.dataset.zoneTarget;
      this.snap(this.windows.find(w=>w.id==='files'));
      return;
    }
    const menuItem = event.target.closest('[data-menu-index]');
    if (menuItem) {
      const run = this.menuActions[+menuItem.dataset.menuIndex][1];
      this.closeMenu();
      run();
      return;
    }
    if (!this.nativeMenu.hidden) { this.closeMenu(); return; }
    const button = event.target.closest('button');
    const id = button?.dataset.action;
    const value = button?.dataset.value;
    if (button?.dataset.windowAction) {
      this.changeWindow(this.windows.find(w=>w.id===button.closest('[data-window]').dataset.window),button.dataset.windowAction,true);
      return;
    }
    if (button?.dataset.face) { this.pickFace(button,event.detail === 0); return; }
    if (button?.dataset.app) {
      if(this.pickedApp?.isConnected){
        if(this.pickedApp!==button)button.insertAdjacentElement('beforebegin',this.pickedApp);
        this.pickedApp.removeAttribute('data-lift');this.pickedApp=null;this.saveAppOrder();return;
      }
      // Safari does not focus a button on click; focus it here so the clicked app keeps focus in every engine.
      if (this.name === 'hero' && document.activeElement !== button) button.focus({preventScroll:true});
      this.barApp(button.dataset.app,this.touchClick(event)); return;
    }
    if (id) { this.action(id,value,button); return; }
    // Zones on touch: tap Documents' title, then a zone (single-pointer path).
    const touch = this.touchClick(event);
    if (this.name === 'zones' && touch && event.target.closest('.desktop-windows [data-window=files] .sample-title') && !event.target.closest('[data-window-action]')) {
      this.zoneChoosing = true; this.showZones(this.zoneLayout,null); return;
    }
    if (event.target.closest('.desktop-windows .sample-window')) return;
    const card = event.target.closest('[data-peek]');
    if (card) { this.bring(this.windows.find(window => window.id === card.dataset.peek)); return; }
    if (!event.target.closest('.flyout,.switcher,.zone-picker')) {
      this.closePreview(); this.closePanel(); this.closeSwitcher();
      if (this.name === 'hero') this.root.focus({preventScroll:true});
    }
  }
  explain(options) { this.callout.show(options); }
  // A chapter's outcome happened (Features prompts listen for this).
  outcome() { this.root.dispatchEvent(new CustomEvent('cala:outcome',{detail:this.name})); }
  action(action,value,button) {
    const s = this.sample;
    const update = () => {
      const focus = document.activeElement === button;
      this.updateFaces();
      this.renderPanel();
      if (focus) {
        const replacement = Array.from(this.flyout.querySelectorAll('[data-action]')).find(candidate => candidate.dataset.action === action && candidate.dataset.value === value);
        (replacement || this.flyout).focus({preventScroll:true});
      }
    };
    switch (action) {
      case 'external':
        if (value === 'join') { this.explain({title:t('v11.joinTitle'),body:t('v11.joinBody'),anchor:button,glyph:icon('video')}); return; }
        {
          const name = app(value).replace(/…$/,'');
          this.explain({title:/^(Open|Abrir|Abre)\b/.test(name) ? name : fill(t('v11.opensTitle'),{app:name}),body:fill(t('v11.opensBody'),{app:name}),anchor:button,row:Boolean(button?.closest('.flyout'))});
        }
        return;
      case 'download-open': announce(fill(t('v9.download-open'),{name:value})); return;
      case 'download-reveal': announce(fill(t('v9.download-reveal'),{name:value})); return;
      case 'download-folder': announce(t('v9.download-folder')); return;
      case 'close-window': this.closeWindow(value); return;
      case 'switch': this.commitSwitcher(value); return;
      case 'start': this.explain({title:t('v11.startTitle'),body:t('v11.startBody'),anchor:button,glyph:icon('grid')}); return;
      case 'desktop': this.toggleDesktop(); return;
      case 'tray-navigation': openTrayPlacement(); return;
      case 'back-more': this.openPanel('more','more',{focus:true}); return;
      case 'panel': this.openPanel(value,this.anchor,{fromMore:this.fromMore,focus:true}); return;
      case 'toggle': s[value] = !s[value]; update(); return;
      case 'system-expand': s.systemExpanded = !s.systemExpanded; break;
      case 'segment': {
        const [key,option] = value.split(':');
        s[key] = option;
        if (key === 'metric') s.systemExpanded = false;
        update(); return;
      }
      case 'network': s.network = value; break;
      case 'device': s.devices = s.devices.includes(value) ? s.devices.filter(device => device !== value) : [...s.devices,value]; break;
      case 'keyboard': s.keyboard = value; break;
      case 'profile': s.profile = value; break;
      case 'trash-confirm': {
        if (!finderAllowed || !s.trash) return;
        const dialog = document.createElement('dialog');
        dialog.className = 'trash-dialog native-shell';
        const form = document.createElement('form');
        form.method = 'dialog';
        form.innerHTML = `<strong>${a('emptyTrashQuestion')}</strong><p>${label('trashPermanent',{count:s.trash})} ${a('cannotUndo')}</p>
          <div><button value="cancel" autofocus>${a('cancel')}</button><button value="empty">${a('emptyTrashConfirm')}</button></div>`;
        dialog.append(form);
        this.root.append(dialog);
        form.addEventListener('submit',event => {
          if (event.submitter?.value === 'empty' && finderAllowed) { s.trash = 0; update(); }
        });
        dialog.addEventListener('close',() => dialog.remove(),{once:true});
        dialog.showModal();
        return;
      }
      case 'month': s.month = value === 'reset' ? 0 : s.month + Number(value); break;
      case 'refresh':
        if (this.panelId === 'claude-codex') {
          const provider = value === 'Codex' ? 1 : 0;
          if (s.quota.pending[provider]) return;
          s.quota.pending[provider] = true;
          this.refreshReadings();
          setTimeout(() => {
            s.quota.observed[provider] = Date.now();
            s.quota.pending[provider] = false;
            this.refreshReadings();
          },700);
        }
        else announce(t('v9.refreshed'));
        return;
      case 'measure-disk': announce(t('v9.measured')); return;
      case 'copy-port': announce(t('v9.portCopy')); return;

      case 'stop-server': s.stopped.push(value); break;
      case 'stop-all': s.stopAll = true; break;
      case 'stop-cancel': s.stopAll = false; break;
      case 'stop-confirm': s.stopAll = false; s.stopped = ['component-library','studio-web','studio-data']; break;
      case 'docker-menu': {
        const running = visibleContainers(s).find(([name]) => name === value)[2];
        this.showMenu(null,button,(s.dockerChanges[value] ?? running) ?
          [['restartContainer',() => { announce(app('restartContainer')); }]] :
          [['removeContainer',() => { s.dockerConfirm = value; update(); }]]);
        return;
      }
      case 'docker-cancel': s.dockerConfirm = null; break;
      case 'docker-remove': s.dockerRemoved.add(value); s.dockerConfirm = null; break;
      case 'docker-change': {
        const running = dockerGroups.flatMap(([,items]) => items).find(([name]) => name === value)[2];
        s.dockerChanges[value] = !(s.dockerChanges[value] ?? running);
        break;
      }
      case 'docker-group': s.dockerCollapsed = s.dockerCollapsed.includes(value) ? s.dockerCollapsed.filter(name => name !== value) : [...s.dockerCollapsed,value]; break;
      case 'project': s.projectOpen = s.projectOpen === value ? null : value; break;
      case 'mail-select':
        s.mailSelected = s.mailSelected.includes(+value) ? s.mailSelected.filter(i => i !== +value) : [...s.mailSelected,+value];
        break;
      case 'mail-open': s.mailOpen = +value; if (!s.mailRead.includes(+value)) s.mailRead.push(+value); break;
      case 'mail-back': s.mailOpen = null; break;
      case 'mail-read': s.mailRead = sampleMessages.map((_,i)=>i); break;
      case 'mail-mark': s.mailRead = [...new Set([...s.mailRead,...s.mailSelected])]; break;
      case 'mail-clear': s.mailSelected = []; break;
      case 'mail-unread':
        s.mailUnread = [...new Set([...s.mailUnread,...s.mailSelected])];
        s.mailRead = s.mailRead.filter(i => !s.mailSelected.includes(i));
        break;
      case 'mail-remove': s.mailRemoved.push(...s.mailSelected); s.mailSelected = []; break;
      case 'task-list':
        this.showMenu(null,button,['Studio','Personal'].map(name => [name,() => {
          const keys = ['taskDone','taskEdits','taskDetails','taskDates','customTasks'];
          this.taskLists.set(s.taskList,Object.fromEntries(keys.map(key=>[key,s[key]])));
          const next = this.taskLists.get(name) || {...samples(),taskDates:fixtureTaskDates(name)};
          for (const key of keys) s[key] = next[key];
          s.taskList = name; s.taskAdding = false; s.taskEditing = null; update();
        },true,s.taskList === name]));
        return;
      case 'task-cancel': s.taskAdding = false; s.taskEditing = null; break;
      case 'task-details':
        button.nextElementSibling.hidden = false; button.hidden = true;
        button.nextElementSibling.querySelector('textarea').focus({preventScroll:true}); return;
      case 'task-date':
        button.nextElementSibling.hidden = false; button.hidden = true;
        button.nextElementSibling.showPicker?.(); return;
      case 'task-add':
        s.taskEditing = null;
        s.taskAdding = !s.taskAdding;
        this.renderPanel();
        this.flyout.querySelector('form input')?.focus({preventScroll:true});
        return;
      case 'task-edit':
        s.taskAdding = false;
        s.taskEditing = s.taskEditing === +value ? null : +value;
        this.renderPanel();
        this.flyout.querySelector('form input')?.focus({preventScroll:true});
        return;
      case 'task-subtasks': s.subtasksOpen = !s.subtasksOpen; break;
      case 'task-toggle': s.taskDone = s.taskDone.includes(+value) ? s.taskDone.filter(index => index !== +value) : [...s.taskDone,+value]; break;
      case 'expand-layouts': this.expandPicker(); return;
      case 'layout':
        if (!this.drag?.window || reduce.matches) this.chooseLayout(+value);
        return;
      default:return;
    }
    update();
  }
}

const displayRoots = Object.fromEntries([...document.querySelectorAll('[data-scene]')].map(root=>[root.dataset.scene,root]));
const mountedDisplays={};
let displaysReady=false;
const displays = new Proxy(mountedDisplays,{
  get(mounted,name){
    if (!displayRoots[name]) return Reflect.get(mounted,name);
    if (mounted[name]) return mounted[name];
    const scene=new Display(displayRoots[name]);
    mounted[name]=scene;
    if(displaysReady)initializeDisplay(scene);
    return scene;
  }
});
function initializeDisplay(scene){
  scene.applyTheme();
  scene.switchInput.setAttribute('aria-label',app('typeSearch'));
  scene.resize();
  if (['taskbar','switcher','zones'].includes(scene.name)) prepareChapter(scene.name);
  if (scene.name === 'themes') prepareSetup(scene);
  if (scene.name === 'placement') scene.initialSnapshot=true;
  if(scene.name==='widgets'&&document.querySelector('#widget-sheet').open)selectWidget(currentWidget,false,false);
}
function startDisplays(){
  displaysReady=true;
  initializeDisplay(displays.hero);
  // Scenes touched before start-up (a deep link opening a sheet) get the same theme, sizing and set-up.
  for(const scene of Object.values(mountedDisplays))if(scene.name!=='hero')initializeDisplay(scene);
  const lazy = new IntersectionObserver(entries=>{
    for(const entry of entries)if(entry.isIntersecting){
      lazy.unobserve(entry.target);
      void displays[entry.target.dataset.scene];
    }
  },{rootMargin:'100% 0px'});
  for(const [name,root] of Object.entries(displayRoots))if(name!=='hero'){
    lazy.observe(root);
    const chapter=root.closest('.v9-chapter,#widgets-catalog,.cala-sheet,#setup');
    chapter?.addEventListener('focusin',()=>{void displays[name];},{once:true});
  }
  const tick=()=>{
    for(const scene of Object.values(mountedDisplays)){
      const r=scene.root.getBoundingClientRect();
      if(r.bottom>0 && r.top<innerHeight)scene.updateClock();
    }
  };
  setInterval(tick,1000);
}
const picker = document.querySelector('.theme-picker');
// v12 "Set up Cala your way" (brief §8): a replica of Settings → Taskbar style and previews driving a live stage.
const setupDefaults = Object.freeze({icon:28,width:uiSizes.previewWidth,delay:uiTiming.previewOpen,transparency:0,theme:'system',align:'left'});
const setupInputs = {icon:document.querySelector('#setup-icon'),width:document.querySelector('#setup-width'),delay:document.querySelector('#setup-delay')};
const setupUnits = {icon:' pt',width:' pt',delay:' ms'};
function setupValue(key,value) {
  const input = setupInputs[key];
  input.value = value;
  input.style.setProperty('--fill',100*(value-input.min)/(input.max-input.min)+'%');
  input.nextElementSibling.textContent = key === 'delay' && +value < 10 ? app('delayNone') : value + setupUnits[key];
  const scene = mountedDisplays.themes;
  if (!scene) return;
  if (key === 'icon') { scene.root.style.setProperty('--icon-size',value+'px'); scene.root.style.setProperty('--bar-height',(+value+20)+'px'); requestAnimationFrame(() => scene.fitBar()); }
  if (key === 'width') { scene.previewWidth = +value; if (scene.previewApp) scene.preview(scene.previewApp); }
  if (key === 'delay') scene.previewDelay = +value;
}
for (const [key,input] of Object.entries(setupInputs)) input.addEventListener('input',() => setupValue(key,input.value));
function setupAlign(mode) {
  for (const button of document.querySelectorAll('[data-align]')) button.setAttribute('aria-checked',String(button.dataset.align === mode));
  mountedDisplays.themes?.nativeBar.setAttribute('data-align',mode);
}
document.querySelector('.setup-segmented').addEventListener('click',event => { const b = event.target.closest('[data-align]'); if (b) setupAlign(b.dataset.align); });
const themePopover = document.querySelector('#setup-theme-popover'), themeButton = document.querySelector('#setup-theme');
themeButton.addEventListener('click',() => { themePopover.hidden = !themePopover.hidden; themeButton.setAttribute('aria-expanded',String(!themePopover.hidden)); });
// Like an NSPopover: Esc or a click outside closes it.
const closeThemePopover = (focus = false) => { if (themePopover.hidden) return; themePopover.hidden = true; themeButton.setAttribute('aria-expanded','false'); if (focus) themeButton.focus({preventScroll:true}); };
document.addEventListener('pointerdown',event => { if (!themePopover.contains(event.target) && !themeButton.contains(event.target)) closeThemePopover(); });
document.addEventListener('keydown',event => { if (event.key === 'Escape' && !themePopover.hidden) { event.preventDefault(); closeThemePopover(themePopover.contains(document.activeElement)); } });
const resetDialog = document.querySelector('#setup-reset-dialog');
document.querySelector('#setup-reset').addEventListener('click',() => resetDialog.showModal());
resetDialog.addEventListener('close',() => {
  if (resetDialog.returnValue !== 'reset') return;
  setupValue('icon',setupDefaults.icon); setupValue('width',setupDefaults.width); setupValue('delay',setupDefaults.delay);
  setTransparency(setupDefaults.transparency); applyTheme(setupDefaults.theme); setupAlign(setupDefaults.align);
});
const setupSection = document.querySelector('#setup');
const setupCallout = new Callout(setupSection);
setupSection.querySelector('.setup-more').addEventListener('click',event => {
  const button = event.target.closest('[data-setup-more]');
  const captions = {hideDock:'hideDockCaption',alsoCmdTab:'alsoCmdTabCaption',hideMenuBar:'hideMenuBarCaption'};
  if (button) setupCallout.show({title:app(button.dataset.setupMore),body:app(captions[button.dataset.setupMore]),anchor:button,glyph:icon('gear')});
});
function prepareSetup(scene) {
  scene.closePanel();
  for (const key of Object.keys(setupInputs)) setupValue(key,setupInputs[key].value);
  setupAlign(document.querySelector('[data-align][aria-checked=true]').dataset.align);
  // One compact prompt over the icons; it leaves after the first reorder.
  const save = scene.saveAppOrder.bind(scene);
  scene.saveAppOrder = () => { save(); scene.setupPrompt = null; scene.updateHint(); scene.reordered = true; };
  scene.setupPrompt = {titleKey:'v12.dragIcons',anchor:() => scene.nativeBar.querySelector('.bar-leading'),glyph:icon('arrows'),compact:true};
  scene.updateHint();
}
function createPicker() {
  picker.innerHTML = themes.map(id => `<label><input type="radio" name="cala-theme" value="${id}">
    <span class="theme-swatch" data-theme="${id}"><i></i><b></b><em></em>${icon('check-circle-fill')}</span><span>${esc(t('theme-' + id))}</span></label>`).join('');
}
function applyTheme(id,remember = true) {
  theme = id;
  for (const scene of Object.values(displays)) scene.applyTheme();
  picker.dataset.theme = id;
  picker.dataset.appearance = displays.hero.root.dataset.appearance;
  // The Settings card replica follows the page scheme, like the app's Settings window follows macOS.
  document.querySelector('#setup-card').dataset.appearance = scheme.matches ? 'light' : 'dark';
  document.querySelector('#setup-theme-popover').dataset.appearance = scheme.matches ? 'light' : 'dark';
  // So do the permission demos and the Settings → Tray pane.
  for (const node of document.querySelectorAll('#perm-demo,#tray-settings')) node.dataset.appearance = scheme.matches ? 'light' : 'dark';
  for (const input of picker.querySelectorAll('input')) input.checked = input.value === id;
  if (remember) setPreference('cala-website-theme',id);
}
const transparencyControl = document.querySelector('#replica-transparency');
function setTransparency(value) {
  transparency = +value;
  transparencyControl.value = value;
  transparencyControl.style.setProperty('--fill',100*value/80+'%');
  transparencyControl.nextElementSibling.textContent = value + ' %';
  for (const scene of Object.values(displays)) scene.applyTheme();
}
transparencyControl.addEventListener('input',() => setTransparency(transparencyControl.value));
picker.addEventListener('change',event => applyTheme(event.target.value));
picker.addEventListener('keydown',event => {
  const delta = {ArrowLeft:-1,ArrowRight:1,ArrowUp:-3,ArrowDown:3}[event.key];
  if (!delta) return;
  event.preventDefault();
  const id = themes[(themes.indexOf(theme)+delta+themes.length) % themes.length];
  applyTheme(id);
  picker.querySelector(`[value="${id}"]`).focus({preventScroll:true});
});
scheme.addEventListener('change',() => applyTheme(theme,false));
createPicker();
applyTheme(theme,false);
setTransparency(0);

document.addEventListener('click',event => {
  const path = event.composedPath();
  if (path.some(node => node instanceof Element && node.matches('[data-guide-control],.scene-controls,.chapter-demo,.switch-keys,.widget-grid,.widget-filter,.cala-sheet,.setup-grid,.themes-grid,#tray-settings'))) return;
  for (const scene of Object.values(displays)) {
    if (path.includes(scene.root)) continue;
    if (scene.name !== 'themes' && !scene.initialSnapshot) scene.closePanel();
    scene.closeMenu();
  }
});

const oldHashes = {
  'feature-thumbnails':'feature-taskbar', 'feature-ai-usage':'widgets?w=claude-codex',
  'feature-slow-mac':'widgets?w=system', 'feature-disk':'widgets?w=disk',
  'feature-calendar':'widgets?w=calendar', 'feature-developer-tools':'widgets?w=servers',
  'feature-themes':'setup', 'feature-smart-zones':'feature-zones', 'feature-tray':'widgets', 'themes':'setup'
};
function pageNavigate(target,{focus,hash,instant=false}={}) {
  if (!target) return;
  const scene = target.querySelector('[data-scene]');
  if(scene)void displays[scene.dataset.scene];
  const heading = focus && (target.querySelector('h2,h3') || target);
  if (heading) {
    if (!heading.hasAttribute('tabindex')) heading.tabIndex = -1;
    heading.focus({preventScroll:true});
  }
  if (hash) history.pushState(null,'','#'+hash);
  target.scrollIntoView({block:'start',behavior:instant || reduce.matches ? 'instant' : 'smooth'});
}
function followHash(initial = false) {
  const current = location.hash.slice(1);
  const hash = (oldHashes[current] || current).replace(/^widgets\?w=join$/,'widgets?w=calendar');
  const previous=history.state?.calaHash;
  const [id,query] = hash.split('?');
  if (id === 'widgets' && query) {
    const widget = new URLSearchParams(query).get('w');
    if(initial || previous!==hash || hash!==current){
      history.replaceState({calaHash:hash},'','#'+hash);
      pageNavigate(document.getElementById('widgets'),{instant:true});
    }
    // v12: a widget deep link opens that widget's sheet.
    if (widgetById[widget]) selectWidget(widget,false,initial);
  } else if (id === 'widgets-placement') {
    history.replaceState({calaHash:hash},'','#'+hash);
    pageNavigate(document.getElementById('widgets'),{instant:true});
    openTrayPlacement();
  } else if (hash && hash !== current) {
    history.replaceState({calaHash:hash},'','#'+hash);
    pageNavigate(document.getElementById(id),{instant:initial});
  }
}
window.addEventListener('hashchange',()=>followHash());
