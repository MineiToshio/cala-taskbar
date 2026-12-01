// v11 hero: the screen starts 16 px below the centred copy band, measured so a wrapped line can never push the CTAs under a window.
const heroStage = document.querySelector('.hero-stage'), heroCopy = document.querySelector('.hero-copy');
const wideHero = matchMedia('(min-width: 1024px)');
function syncScreen() {
  if (!wideHero.matches) { heroStage.style.removeProperty('--screen-top'); return; }
  const top = heroCopy.getBoundingClientRect().bottom - heroStage.getBoundingClientRect().top + 16;
  heroStage.style.setProperty('--screen-top',Math.round(top * 100) / 100 + 'px');
}
syncScreen();
new ResizeObserver(syncScreen).observe(heroCopy);
wideHero.addEventListener('change',syncScreen);
// v12 phone header: a Menu button opens a top sheet with the four section links.
const menuButton = document.querySelector('#menu-button'), menuSheet = document.querySelector('#menu-sheet');
function setMenu(open,restore = true) {
  menuSheet.hidden = !open;
  menuButton.setAttribute('aria-expanded',String(open));
  if (open) menuSheet.querySelector('a').focus({preventScroll:true});
  else if (restore) menuButton.focus({preventScroll:true});
}
menuButton.addEventListener('click',() => setMenu(menuSheet.hidden));
menuSheet.addEventListener('click',event => { if (event.target.closest('a')) setMenu(false,false); });
document.addEventListener('keydown',event => { if (event.key === 'Escape' && !menuSheet.hidden) setMenu(false); });
document.addEventListener('pointerdown',event => { if (!menuSheet.hidden && !menuSheet.contains(event.target) && !menuButton.contains(event.target)) setMenu(false,false); });
// Phones show the language as a short code, so the header stays one uncrowded row.
const compactHeader = matchMedia('(max-width: 767px)');
function compactLanguage() {
  for (const option of languageSelect.options) option.textContent = compactHeader.matches ? option.value.toUpperCase() : option.value === 'es' ? 'Español' : 'English';
}
compactLanguage();
compactHeader.addEventListener('change',compactLanguage);
const hero = displays.hero;
const tourStart = document.querySelector('#tour-start');
const tourButtons = document.querySelector('#tour-buttons');
const pointer = document.querySelector('.tour-pointer');
const captions = [() => t('v10.tourFinder'),() => t('v10.tourSwitch'),() => t('v10.tourZones'),() => t('v11.tourWidgets')];
const tourControl = id => document.querySelector('#tour-'+id);
const tourLayers = [document.querySelector('#hero-rest'),tourButtons,tourControl('end-card')];
let tour, cardTimer, widgetTimer;

function setTourLayer(index) {
  for (const [i,layer] of tourLayers.entries()) {
    layer.hidden=false;
    layer.inert=i!==index;
    layer.toggleAttribute('data-inactive',i!==index);
  }
}
function refreshTour() {
  if (!tour) return;
  tourControl('count').textContent = (tour.step+1)+' / '+captions.length;
  tourControl('progress').textContent = tour.fallback ? t('v10.tourFallback') : captions[tour.step]();
  tourControl('key').hidden = tour.step === 0 || tour.step === 3;
  tourControl('key').innerHTML = tour.step === 1 ? '<kbd data-key="option">⌥</kbd><kbd data-key="tab">Tab</kbd>' : '<kbd data-key="shift">⇧</kbd>';
  const manual=tour.manual || reduce.matches;
  tourControl('pause').hidden = manual;
  tourControl('pause').textContent = tour.paused ? t('demo.resume') : t('demo.pause');
  tourControl('next').hidden = tourControl('back').hidden = !manual;
  tourControl('back').disabled = tour.step === 0;
}

// v12 global pointer pacing (brief-v12 §6), shared by the hero tour and every Show demo.
// Travel: clamp(650, 400 + 0.8·d, 1500) ms, lengthened when needed so the pointer never tops 1000 px/s
// with this easing (its peak speed is 2.625 × the average).
const travel = Object.freeze({min:650,base:400,perPx:0.8,max:1500,topSpeed:1,easePeak:2.625,hardCap:0.8});
const travelEasing = 'cubic-bezier(.45,0,.25,1)';
// A CSS cubic-bezier() as a function of progress, so the pointer can be painted per frame with the same curve.
function easeFrom(curve) {
  const [x1,y1,x2,y2]=curve.match(/[\d.]+/g).map(Number);
  const bx=3*x1,cx=3*(x2-x1)-bx,ax=1-bx-cx,by=3*y1,cy=3*(y2-y1)-by,ay=1-by-cy;
  const X=t=>((ax*t+cx)*t+bx)*t,Y=t=>((ay*t+cy)*t+by)*t;
  return f=>{if(f<=0)return 0;if(f>=1)return 1;let lo=0,hi=1;for(let i=0;i<24;i++){const m=(lo+hi)/2;if(X(m)<f)lo=m;else hi=m;}return Y((lo+hi)/2);};
}
const tourPace = Object.freeze({appear:400,captionLead:600,settle:400,press:140,observe:1400,observeSurface:1400,betweenSteps:300,previewPeek:600,
  optionToTab:600,tabInterval:1000,holdRelease:700,keyTap:160,grabDwell:450,pull:500,overlayPause:800,glide:1400,dragSpeed:450,targetHold:1000,
  peekSweep:900,typing:220,stripMove:1000,stripOption:600,layoutHold:900,stripGlide:1200,widgetClose:1200});
const keyHud = document.querySelector('.key-hud');
// v11 keycap HUD (brief §5): light keys with labels, centred on the hero screen, 20 px above the bar, at every width.
// It fades in with the first key and stays until 500 ms after the last key goes up.
const hudTiming = Object.freeze({linger:500,fade:120});
let hudTimer = 0;
function placeKeyHud() {
  const stage = heroStage.getBoundingClientRect(), screen = hero.region(), bar = hero.nativeBar.getBoundingClientRect();
  keyHud.style.left = screen.left + screen.width / 2 - stage.left + 'px';
  keyHud.style.top = bar.top - 20 - keyHud.offsetHeight - stage.top + 'px';
}
function showKeys(keys,down = []) {
  for (const hud of [keyHud,tourControl('key')]) {
    if (!hud) continue;
    for (const key of hud.querySelectorAll('[data-key]')) {
      if (hud === keyHud) key.hidden = !keys.includes(key.dataset.key);
      key.toggleAttribute('data-down',down.includes(key.dataset.key));
    }
  }
  clearTimeout(hudTimer);
  if (keys.length) {
    const appearing = keyHud.hidden;
    keyHud.hidden = false;
    placeKeyHud();
    hero.hudBand = keyHud.offsetHeight + 36;
    if (appearing) { keyHud.removeAttribute('data-shown'); requestAnimationFrame(() => keyHud.setAttribute('data-shown','')); }
    if (hero.switchState) hero.renderSwitcher();
  } else if (!keyHud.hidden) {
    hudTimer = setTimeout(() => { keyHud.hidden = true; keyHud.removeAttribute('data-shown'); hero.hudBand = 0; if (hero.switchState) hero.renderSwitcher(); },hudTiming.linger);
  }
}
addEventListener('resize',() => { if (!keyHud.hidden) placeKeyHud(); });
const travelTime = distance => Math.max(Math.max(travel.min,Math.min(travel.max,travel.base+travel.perPx*distance)),Math.ceil(distance*travel.easePeak/travel.topSpeed));
// A guided drag segment: its peak speed stays at or under tourPace.dragSpeed px/s and it never lasts less than the floor.
// Drags ease in over the first fifth, glide at a steady speed and ease out over the last fifth, so the peak is 1.25 × the average.
const dragRamp = 0.2, dragPeak = 1/(1-dragRamp);
const dragEase = f => f<dragRamp ? dragPeak*f*f/(2*dragRamp) : f>1-dragRamp ? 1-dragPeak*(1-f)**2/(2*dragRamp) : dragPeak*(dragRamp/2+f-dragRamp);
const dragTime = (distance,floor) => Math.max(floor,Math.ceil(distance*dragPeak/tourPace.dragSpeed*1000));
const frame = () => new Promise(resolve=>requestAnimationFrame(resolve));
class Tour {
  constructor(scene,cursor) {
    this.scene=scene;
    this.cursor=cursor;
    this.stage=cursor.parentElement;
    this.abort=new AbortController();
    this.step=0;
    this.snapshots=[];
    this.pausedAt=null;
    this.pausedTotal=0;
  }
  // Tour time is wall-clock time minus paused time, so the tour keeps its length at any frame rate.
  get paused() { return this.pausedAt!==null; }
  set paused(value) {
    const now=performance.now();
    if(value && this.pausedAt===null) this.pausedAt=now;
    else if(!value && this.pausedAt!==null){ this.pausedTotal+=now-this.pausedAt; this.pausedAt=null; }
    if(this.animation) value ? this.animation.pause() : this.animation.play();
  }
  clock() { return (this.pausedAt ?? performance.now())-this.pausedTotal; }
  sleep(ms) {
    const signal=this.abort.signal;
    return new Promise(resolve=>{
      const done=()=>{clearTimeout(id);signal.removeEventListener('abort',done);resolve();};
      const id=setTimeout(done,Math.max(0,ms));
      signal.addEventListener('abort',done);
    });
  }
  async progress(duration,update) {
    const start=this.clock();
    for(;;){
      this.abort.signal.throwIfAborted();
      const elapsed=this.clock()-start;
      if(elapsed>=duration)break;
      if(!this.paused)update(elapsed/duration);
      // Next frame or the deadline, whichever comes first: a slow frame rate cannot stretch a wait.
      await Promise.race([frame(),this.sleep(this.paused?100:duration-elapsed)]);
    }
    this.abort.signal.throwIfAborted();
    update(1);
  }
  wait(ms) { return this.progress(ms,()=>{}); }
  paint(x,y,art) {
    this.x=x;this.y=y;
    const stage=this.stage.getBoundingClientRect();
    Object.assign(this.cursor.style,{left:x-stage.left-2+'px',top:y-stage.top-1+'px'});
    if (art && art !== this.art) {
      this.cursor.firstElementChild.innerHTML = art === 'arrow' ? pointerArt.slice(pointerArt.indexOf('<path'),pointerArt.indexOf('</svg>')) : handArt;
      this.art=art;
    }
  }
  target(node) {
    if(!node)return null;
    const r=node.getBoundingClientRect(), clip=this.scene.root.getBoundingClientRect();
    const l=Math.max(r.left,clip.left,0),t=Math.max(r.top,clip.top,0);
    const b=Math.min(r.bottom,clip.bottom,innerHeight),rgt=Math.min(r.right,clip.right,innerWidth);
    if(rgt-l<8 || b-t<8)return null;
    return {x:l+(rgt-l)*.5,y:t+(b-t)*.5};
  }
  async move(resolve,art,onMove) {
    let aim=resolve();
    if(!aim)return;
    // Start from where the pointer is drawn: if the page scrolled since the last paint, it moved with its stage.
    if(!this.cursor.hidden){const drawn=this.cursor.getBoundingClientRect();if(drawn.width){this.x=drawn.x+2;this.y=drawn.y+1;}}
    // One leg: the travel curve sampled every 16 ms, each sample slowed if needed so no segment tops travel.hardCap
    // (800 px/s), then played by the compositor with linear steps. Position stays a function of frame time.
    const legTo=to=>{
      const from={x:this.x,y:this.y},aim=to;
      const duration=travelTime(Math.hypot(aim.x-from.x,aim.y-from.y));
      const leg={duration,easing:travelEasing,from,aim};
      const ease=easeFrom(leg.easing),count=Math.max(2,Math.ceil(duration/16)),points=[{x:0,y:0,t:0}];
      for(let i=1;i<=count;i++){
        const e=ease(i/count),x=(aim.x-from.x)*e,y=(aim.y-from.y)*e,prev=points[i-1];
        points.push({x,y,t:prev.t+Math.max(duration/count,Math.hypot(x-prev.x,y-prev.y)/travel.hardCap)});
      }
      const total=points.at(-1).t;
      this.paint(from.x,from.y,art);
      leg.animation=this.cursor.animate(points.map(p=>({translate:`${p.x}px ${p.y}px`,offset:p.t/total})),{duration:total,easing:'linear',fill:'forwards'});
      this.animation=leg.animation;
      return leg;
    };
    let leg=legTo(aim);
    this.cursor.dataset.travel='';
    try {
      for(;;){
        this.abort.signal.throwIfAborted();
        if(this.paused){ if(leg.animation.playState!=='paused')leg.animation.pause(); }
        else if(leg.animation.playState==='paused')leg.animation.play();
        const visual=this.cursor.getBoundingClientRect();
        onMove?.(visual.x+2,visual.y+1);
        if(leg.animation.playState==='finished')break;
        const next=resolve();
        if(!this.paused && next && Math.hypot(next.x-leg.aim.x,next.y-leg.aim.y)>1){
          this.x=visual.x+2;this.y=visual.y+1;
          leg.animation.cancel();
          leg=legTo(next);
        }
        await Promise.race([frame(),leg.animation.finished.catch(()=>{}),this.sleep(this.paused?100:250)]);
      }
    } finally {
      leg.animation.cancel();
      this.animation=null;
      delete this.cursor.dataset.travel;
    }
    this.paint(leg.aim.x,leg.aim.y,art);onMove?.(leg.aim.x,leg.aim.y);
  }
  async press(node,action) {
    // The target is resolved again at press time: the bar may have re-rendered its buttons meanwhile.
    const resolve=typeof node==='function'?node:()=>node;
    const inside=()=>{const target=resolve(),hit=document.elementFromPoint(this.x,this.y);return Boolean(target&&hit&&target.contains(hit));};
    if (!inside()) return false;
    await this.wait(tourPace.settle);
    if (!inside()) return false;
    this.cursor.dataset.pressed='';
    await this.wait(tourPace.press);
    delete this.cursor.dataset.pressed;
    action();
    return true;
  }
  keys(keys,down=[]) { showKeys(keys,down); }
  async tap(key,held) {
    this.keys(held,[...held.filter(item=>item!=='tab'),key]);
    await this.wait(tourPace.keyTap);
    this.keys(held,held.filter(item=>item!=='tab'));
  }
  snapshot() {
    return {windows:structuredClone(this.scene.windows),front:this.scene.front};
  }
  restore(snapshot) {
    this.scene.windows=structuredClone(snapshot.windows);
    this.scene.front=snapshot.front;
    this.scene.closeSwitcher();this.scene.hideZones();this.scene.closePanel();
    this.scene.renderWindows();this.scene.refreshAppIndicators();
  }
  reset() {
    const s=this.scene;
    for(const id of s.launches?.values()||[])clearTimeout(id);
    s.launches?.clear();
    s.running.delete('mailApp');
    s.desktopSnapshot=null;
    s.windows=s.seedWindows();
    s.front='studio';
    s.autoHide(false);s.closePanel();s.closePreview();s.closeSwitcher();s.closeMenu();s.hideZones();s.renderBar();s.renderWindows();
  }
  apply(index,widget) {
    const s=this.scene, files=s.windows.find(w=>w.id==='files');
    if(index===0)s.bring(files);
    if(index===1){
      // Same keys as the animated step: Option + Tab, Tab, release.
      s.openSwitcher();
      if(s.switchState){s.switchState.index=(s.switchState.index+1)%s.switchWindows().length;s.commitSwitcher();}
    }
    if(index===2){
      s.showZones(0,1);
      s.snap(files);
      announce(t('v10.tourSnapped'));
    } else if(index===3){
      if(widget==='calendar'){ s.openPanel('calendar','calendar'); announce(t('v11.calendarOpened')); }
      else { const inMore=!s.visibleFaces().includes('system'); s.openPanel('system',inMore?'more':'system',{fromMore:inMore}); announce(t('v11.systemOpened')); }
    } else s.announceFront();
  }
  async run() {
    const s=this.scene, file=()=>s.windowNodes.get('files').querySelector('.sample-title');
    const start=this.startBox, bar=s.nativeBar.getBoundingClientRect();
    // Start a short hop from Finder, so the first click lands within about 3 s of pressing the button.
    const finder=s.nativeBar.querySelector('.bar-app[data-app=files]:not([hidden])')?.getBoundingClientRect();
    if(finder&&finder.width)this.paint(finder.x+finder.width/2+Math.min(180,innerWidth*.3),finder.y-Math.min(150,s.region().height*.3),'arrow');
    else this.paint(innerWidth>=1024 ? start.x+start.width/2 : bar.x+36,innerWidth>=1024 ? start.y+start.height/2 : bar.top-60,'arrow');
    this.cursor.hidden=false;
    await this.wait(tourPace.appear);
    for(let index=0;index<captions.length;index++){
      this.step=index;
      this.snapshots[index]=this.snapshot();
      refreshTour();
      // The caption leads: it is read before the pointer moves.
      await this.wait(tourPace.captionLead);
      if(index===0){
        const icon=()=>s.nativeBar.querySelector('.bar-app[data-app=files]:not([hidden])');
        let target=icon;
        if(!icon() || !this.target(icon())){target=file;this.fallback=true;refreshTour();}
        await this.move(()=>target()&&this.target(target()),this.fallback?'arrow':'hand');
        // The guide's hover opens Finder's window preview through the same path as the visitor's; the click then hides it.
        if(!this.fallback){ s.schedulePreview('files'); await this.wait(tourPace.previewPeek); }
        if(!await this.press(target,()=>this.apply(0))){
          target=file;this.fallback=true;refreshTour();
          await this.move(()=>this.target(file()),'arrow');
          if(!await this.press(file,()=>this.apply(0))) { finishTour(this,{restoreButton:true}); return; }
        }
        await this.wait(tourPace.observe);
        this.fallback=false;
      } else if(index===1) {
        // The pointer rests; the keys do the work: ⌥ down, Tab, Tab, release.
        this.keys(['option','tab'],['option']);
        await this.wait(tourPace.optionToTab);
        await this.tap('tab',['option','tab']);
        s.openSwitcher();
        await this.wait(tourPace.tabInterval);
        await this.tap('tab',['option','tab']);
        s.switchState.index=(s.switchState.index+1)%s.switchWindows().length;
        s.renderSwitcher();
        await this.wait(tourPace.holdRelease);
        this.keys(['option','tab']);
        s.commitSwitcher();
        s.announceFront();
        this.keys([]);
        await this.wait(tourPace.observe);
      } else if(index===2) {
        await this.move(()=>this.target(file()),'arrow');
        const node=s.windowNodes.get('files'), model=s.windows.find(w=>w.id==='files');
        if(!await this.press(file,()=>{
          s.bring(model);
          s.drag={guided:true,window:true,hero:true,node,model};
        })) { finishTour(this,{restoreButton:true}); return; }
        const initial=s.windowFrame(model), origin={x:this.x,y:this.y};
        await this.wait(tourPace.grabDwell);
        await this.progress(tourPace.pull,f=>{
          this.paint(origin.x+f*40,origin.y,'hand');
          model.freeFrame=s.clampFrame({...initial,left:initial.left+f*40});
          s.placeWindow(model,node);
        });
        this.keys(['shift'],['shift']);
        s.showZones(0,null);
        await this.wait(tourPace.overlayPause);
        const from={x:this.x,y:this.y}, region0=s.region();
        const goal={x:region0.x+region0.width*.75,y:region0.y+region0.height*.5};
        await this.progress(dragTime(Math.hypot(goal.x-from.x,goal.y-from.y),tourPace.glide),f=>{
          const region=s.region();
          const end={x:region.x+region.width*.75,y:region.y+region.height*.5};
          const ease=dragEase(f);
          this.paint(from.x+(end.x-from.x)*ease,from.y+(end.y-from.y)*ease,'hand');
          model.freeFrame=s.clampFrame({...initial,left:initial.left+this.x-origin.x,top:initial.top+this.y-origin.y});
          s.placeWindow(model,node);
          s.pickZone(this.x,this.y,false);
        });
        await this.wait(tourPace.targetHold);
        s.drag=null;
        this.keys([]);
        s.snap(model);
        announce(t('v10.tourSnapped'));
        await this.wait(tourPace.observeSurface);
      } else {
        // Step 4: the tray opens widgets. Calendar from the clock, then CPU and memory (through More if it lives there).
        const clock=()=>s.nativeBar.querySelector('[data-face=calendar]');
        await this.move(()=>clock()&&this.target(clock()),'hand');
        if(!await this.press(clock,()=>{s.pickFace(clock(),false);announce(t('v11.calendarOpened'));})) { finishTour(this,{restoreButton:true}); return; }
        await this.wait(tourPace.observeSurface);
        const barFace=()=>s.nativeBar.querySelector('.bar-trailing > [data-face=system]');
        if(!barFace()){
          const more=()=>s.nativeBar.querySelector('[data-face=more]');
          await this.move(()=>more()&&this.target(more()),'hand');
          if(!await this.press(more,()=>s.pickFace(more(),false))) { finishTour(this,{restoreButton:true}); return; }
          await this.wait(tourPace.observeSurface);
        }
        const cpu=()=>barFace() || s.flyout.querySelector('.more-grid [data-face=system]');
        await this.move(()=>cpu()&&this.target(cpu()),'hand');
        if(!await this.press(cpu,()=>{s.pickFace(cpu(),false);announce(t('v11.systemOpened'));})) { finishTour(this,{restoreButton:true}); return; }
        await this.wait(tourPace.observeSurface);
      }
      if(reduce.matches){this.cursor.hidden=true;return;}
      if(index<captions.length-1) await this.wait(tourPace.betweenSteps);
    }
    finishTour(this);
  }
}

function stopTourCard() {
  if (tourLayers[2].contains(document.activeElement)) {
    tourLayers[2].addEventListener('focusout',()=>requestAnimationFrame(stopTourCard),{once:true});
  } else if (!tour) setTourLayer(0);
}
function finishTour(active,{restoreButton=false}={}) {
  if(tour!==active)return;
  active.abort.abort();
  active.animation?.cancel();
  if(hero.drag?.guided) hero.drag=null;
  hero.hideZones();
  active.keys?.([]);
  if(active.step===captions.length-1)hero.clockDone=true;
  // The tour already showed the drag; the drag label does not come back afterwards.
  hero.dragTaught=true;
  pointer.hidden=true;
  delete pointer.dataset.pressed;
  hero.root.removeAttribute('data-touring');
  hero.updateHint();
  tour=null;
  if(restoreButton){
    setTourLayer(0);
    tourStart.focus({preventScroll:true});
  }else{
    const fromTour=tourButtons.contains(document.activeElement);
    setTourLayer(2);
    if(fromTour)tourControl('again').focus({preventScroll:true});
    cardTimer=setTimeout(stopTourCard,6000);
    // The last widget panel closes shortly after the end card shows, uncovering the snapped Documents window.
    clearTimeout(widgetTimer);
    widgetTimer=setTimeout(()=>{ if(!tour && ['system','more','calendar'].includes(hero.panelId)) hero.closePanel(); },tourPace.widgetClose);
  }
}
// Arrival hint: once, after a short rest, the pointer glides toward Finder (about 1.5 s) and fades.
// It never clicks, never loops and is skipped with reduced motion; the tour still starts only on request.
const idleHint={state:'waiting',animation:null,timer:0};
function stopIdleHint() {
  clearTimeout(idleHint.timer);
  if(idleHint.state==='playing'){ idleHint.animation?.cancel(); if(!tour)pointer.hidden=true; }
  idleHint.state='done';
}
function playIdleHint() {
  if(idleHint.state!=='waiting')return;
  idleHint.state='done';
  if(tour || reduce.matches || document.hidden || scrollY>40)return;
  const icon=hero.nativeBar.querySelector('.bar-app[data-app=files]:not([hidden])');
  const guide=new Tour(hero,pointer);
  const aim=icon&&guide.target(icon);
  if(!aim)return;
  const region=hero.region();
  const from={x:Math.min(region.right-48,aim.x+Math.max(180,region.width*.32)),y:Math.max(region.top+48,aim.y-Math.min(240,region.height*.42))};
  guide.paint(from.x,from.y,'arrow');
  pointer.hidden=false;
  idleHint.state='playing';
  const glide=`${aim.x-from.x}px ${aim.y-from.y}px`;
  idleHint.animation=pointer.animate([
    {translate:'0 0',opacity:0},{translate:'0 0',opacity:1,offset:.1,easing:'cubic-bezier(.3,0,.2,1)'},
    {translate:glide,opacity:1,offset:.72},{translate:glide,opacity:0}
  ],{duration:Math.max(2400,Math.ceil(Math.hypot(aim.x-from.x,aim.y-from.y)*2.565/travel.hardCap/.62)),easing:'linear'}); // glide (62 %, curve peak 2.565×) ≤ hardCap
  idleHint.animation.finished.then(()=>{ if(idleHint.state==='playing'){ idleHint.state='done'; if(!tour)pointer.hidden=true; } },()=>{});
}
idleHint.timer=setTimeout(playIdleHint,1400);
for(const type of ['pointerdown','keydown','wheel','touchstart'])addEventListener(type,stopIdleHint,{capture:true,passive:true});
addEventListener('scroll',()=>{ if(scrollY>40)stopIdleHint(); },{passive:true});

async function startTour() {
  stopIdleHint();
  if(tour)return;
  clearTimeout(cardTimer);
  clearTimeout(widgetTimer);
  const active=new Tour(hero,pointer);
  tour=active;
  active.startBox=(tourLayers[0].inert ? tourControl("again") : tourStart).getBoundingClientRect();
  active.reset();
  hero.root.setAttribute('data-touring','');hero.updateHint();
  if(hero.root.getBoundingClientRect().bottom>innerHeight+1){
    const scroll = new Promise(resolve=>{
      window.addEventListener('scrollend',resolve,{once:true,signal:active.abort.signal});
      setTimeout(resolve,700);
    });
    window.scrollTo({top:Math.max(0,hero.root.getBoundingClientRect().bottom+scrollY-innerHeight),behavior:reduce.matches?'instant':'smooth'});
    if(!reduce.matches)await scroll;
  }
  if(tour!==active)return;
  setTourLayer(1);
  refreshTour();
  if(reduce.matches){
    active.manual=true;
    active.snapshots.push(active.snapshot());
    tourControl('next').focus({preventScroll:true});
    return;
  }
  tourControl('pause').focus({preventScroll:true});
  active.run().catch(error=>{
    if(error.name!=='AbortError') { console.error(error); finishTour(active,{restoreButton:true}); }
  });
}
setTourLayer(0);
tourStart.addEventListener('click',startTour);
tourControl('again').addEventListener('click',startTour);
// The HUD mirrors the visitor's own Option + Tab while the hero stage has focus.
hero.root.addEventListener('keydown',event=>{
  if(tour)return;
  if(event.key==='Alt')showKeys(['option','tab'],['option']);
  else if(event.key==='Tab'&&event.altKey){showKeys(['option','tab'],['option','tab']);setTimeout(()=>{if(!tour&&!keyHud.hidden)showKeys(['option','tab'],['option']);},160);}
});
hero.root.addEventListener('keyup',event=>{if(!tour&&event.key==='Alt')showKeys([]);});
tourControl('pause').addEventListener('click',()=>{ if(tour){tour.paused=!tour.paused;refreshTour();} });
tourControl('close').addEventListener('click',()=>{if(tour)finishTour(tour,{restoreButton:true});});
tourControl('next').addEventListener('click',()=>{
  if(!tour)return;
  tour.apply(tour.step);
  if(tour.step===captions.length-1){finishTour(tour);return;}
  tour.step++;
  tour.snapshots[tour.step]=tour.snapshot();
  refreshTour();
});
tourControl('back').addEventListener('click',()=>{
  if(tour?.step>0){tour.step--;tour.restore(tour.snapshots[tour.step]);refreshTour();}
});
hero.root.addEventListener('pointerdown',()=>{if(tour)finishTour(tour);});
hero.root.addEventListener('wheel',event=>{if(tour&&Math.abs(event.deltaY)>40)finishTour(tour);},{passive:true});
hero.root.addEventListener('keydown',event=>{
  if(tour && (event.key!=='Escape' || !event.defaultPrevented)) finishTour(tour);
});
tourButtons.addEventListener('keydown',event=>{
  if(event.key==='Escape' && tour){event.preventDefault();finishTour(tour,{restoreButton:true});}
});

reduce.addEventListener('change',()=>{
  if(!tour || !reduce.matches || tour.manual)return;
  const previous=tour;
  const quiet=new Tour(hero,pointer);
  quiet.manual=true;
  quiet.step=previous.step;
  quiet.snapshots=previous.snapshots;
  previous.abort.abort();
  previous.animation?.cancel();
  if(hero.drag?.guided)hero.drag=null;
  pointer.hidden=true;
  delete pointer.dataset.pressed;
  tour=quiet;
  quiet.restore(quiet.snapshots[quiet.step] || quiet.snapshot());
  refreshTour();
  tourControl('next').focus({preventScroll:true});
});
