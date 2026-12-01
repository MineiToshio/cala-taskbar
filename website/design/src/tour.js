// Phones show the language as a short code, so the header stays one uncrowded row.
const compactHeader = matchMedia('(max-width: 520px)');
function compactLanguage() {
  for (const option of languageSelect.options) option.textContent = compactHeader.matches ? option.value.toUpperCase() : option.value === 'es' ? 'Español' : 'English';
}
compactLanguage();
compactHeader.addEventListener('change',compactLanguage);
const hero = displays.hero;
const tourStart = document.querySelector('#tour-start');
const tourButtons = document.querySelector('#tour-buttons');
const pointer = document.querySelector('.tour-pointer');
const captions = [() => t('v10.tourFinder'),() => t('v10.tourSwitch'),() => t('v10.tourZones')];
const tourControl = id => document.querySelector('#tour-'+id);
const tourLayers = [document.querySelector('#hero-rest'),tourButtons,tourControl('end-card')];
let tour, cardTimer;

function setTourLayer(index) {
  for (const [i,layer] of tourLayers.entries()) {
    layer.hidden=false;
    layer.inert=i!==index;
    layer.toggleAttribute('data-inactive',i!==index);
  }
}
function refreshTour() {
  if (!tour) return;
  tourControl('count').textContent = (tour.step+1)+' / 3';
  tourControl('progress').textContent = tour.fallback ? t('v10.tourFallback') : captions[tour.step]();
  tourControl('key').hidden = tour.step === 0;
  tourControl('key').innerHTML = tour.step === 1 ? '<kbd data-key="option">⌥</kbd><kbd data-key="tab">Tab</kbd>' : '<kbd data-key="shift">⇧</kbd>';
  const manual=tour.manual || reduce.matches;
  tourControl('pause').hidden = manual;
  tourControl('pause').textContent = tour.paused ? t('demo.resume') : t('demo.pause');
  tourControl('next').hidden = tourControl('back').hidden = !manual;
  tourControl('back').disabled = tour.step === 0;
}

const travel = Object.freeze({min:320,base:200,perPx:0.45,max:750});
// Reading pace of the guided tour, about 11 s in all: a beat to read each caption and to see each result.
const tourPace = Object.freeze({appear:400,read:600,result:1000,optionDown:350,tabHold:800,release:300,grab:160,pull:320,glide:1300,hover:350,snapped:1300});
const keyHud = document.querySelector('.key-hud');
const travelTime = distance => Math.max(travel.min,Math.min(travel.max,travel.base+travel.perPx*distance));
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
    const r=node.getBoundingClientRect(), clip=this.scene.root.getBoundingClientRect();
    const l=Math.max(r.left,clip.left,0),t=Math.max(r.top,clip.top,0);
    const b=Math.min(r.bottom,clip.bottom,innerHeight),rgt=Math.min(r.right,clip.right,innerWidth);
    if(rgt-l<8 || b-t<8)return null;
    return {x:l+(rgt-l)*.5,y:t+(b-t)*.5};
  }
  async move(resolve,art,onMove) {
    let aim=resolve();
    while(aim){
      const from={x:this.x,y:this.y};
      const duration=travelTime(Math.hypot(aim.x-from.x,aim.y-from.y));
      const animation=this.cursor.animate([{translate:'0 0'},{translate:`${aim.x-from.x}px ${aim.y-from.y}px`}],{duration,easing:'cubic-bezier(.3,0,.2,1)',fill:'forwards'});
      this.animation=animation;
      this.paint(from.x,from.y,art);
      let changed=false;
      try {
        while(animation.playState!=='finished'){
          this.abort.signal.throwIfAborted();
          if(this.paused){ if(animation.playState!=='paused')animation.pause(); }
          else if(animation.playState==='paused')animation.play();
          const visual=this.cursor.getBoundingClientRect();
          onMove?.(visual.x+2,visual.y+1);
          const next=resolve();
          if(!this.paused && next && Math.hypot(next.x-aim.x,next.y-aim.y)>1){
            const current=this.cursor.getBoundingClientRect();
            this.paint(current.x+2,current.y+1,art);
            aim=next; changed=true; break;
          }
          await Promise.race([frame(),animation.finished.catch(()=>{}),this.sleep(this.paused?100:250)]);
        }
      } finally {
        animation.cancel();
        this.animation=null;
      }
      if(!changed){ this.paint(aim.x,aim.y,art);onMove?.(aim.x,aim.y);return; }
    }
  }
  async press(node,action) {
    // The target is resolved again at press time: the bar may have re-rendered its buttons meanwhile.
    const resolve=typeof node==='function'?node:()=>node;
    const inside=()=>{const target=resolve(),hit=document.elementFromPoint(this.x,this.y);return Boolean(target&&hit&&target.contains(hit));};
    if (!inside()) return false;
    await this.wait(120);
    if (!inside()) return false;
    this.cursor.dataset.pressed='';
    await this.wait(90);
    delete this.cursor.dataset.pressed;
    action();
    return true;
  }
  keys(keys,down=[]) {
    for (const hud of [keyHud,tourControl('key')]) {
      if (!hud) continue;
      for (const key of hud.querySelectorAll('kbd')) {
        key.hidden = hud===keyHud && !keys.includes(key.dataset.key);
        key.toggleAttribute('data-down',down.includes(key.dataset.key));
      }
    }
    // On the desktop layout the keys also show on the stage; stacked layouts keep them in the narration, next to the stage.
    if (keyHud) keyHud.hidden = !keys.length || innerWidth < 1024 || this.scene.region().height < 300;
  }
  async tap(key,held) {
    this.keys(held,[...held.filter(item=>item!=='tab'),key]);
    await this.wait(160);
    this.keys(held,held.filter(item=>item!=='tab'));
  }
  snapshot() {
    return {windows:structuredClone(this.scene.windows),front:this.scene.front};
  }
  restore(snapshot) {
    this.scene.windows=structuredClone(snapshot.windows);
    this.scene.front=snapshot.front;
    this.scene.closeSwitcher();this.scene.hideZones();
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
  apply(index) {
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
    } else s.announceFront();
  }
  async run() {
    const s=this.scene, file=()=>s.windowNodes.get('files').querySelector('.sample-title');
    const start=this.startBox, bar=s.nativeBar.getBoundingClientRect();
    this.paint(innerWidth>=1024 ? start.x+start.width/2 : bar.x+36,innerWidth>=1024 ? start.y+start.height/2 : bar.top-60,'arrow');
    this.cursor.hidden=false;
    await this.wait(tourPace.appear);
    for(let index=0;index<3;index++){
      this.step=index;
      this.snapshots[index]=this.snapshot();
      refreshTour();
      if(index>0)await this.wait(tourPace.read);
      if(index===0){
        const icon=()=>s.nativeBar.querySelector('.bar-app[data-app=files]:not([hidden])');
        let target=icon;
        if(!icon() || !this.target(icon())){target=file;this.fallback=true;refreshTour();}
        await this.move(()=>target()&&this.target(target()),this.fallback?'arrow':'hand');
        if(!await this.press(target,()=>this.apply(0))){
          target=file;this.fallback=true;refreshTour();
          await this.move(()=>this.target(file()),'arrow');
          if(!await this.press(file,()=>this.apply(0))) { finishTour(this,{restoreButton:true}); return; }
        }
        await this.wait(tourPace.result);
        this.fallback=false;
      } else if(index===1) {
        // The pointer rests; the keys do the work. Option is held, Tab is pressed twice, then Option is released.
        this.keys(['option','tab'],['option']);
        await this.wait(tourPace.optionDown);
        await this.tap('tab',['option','tab']);
        s.openSwitcher();
        await this.wait(tourPace.tabHold);
        await this.tap('tab',['option','tab']);
        s.switchState.index=(s.switchState.index+1)%s.switchWindows().length;
        s.renderSwitcher();
        await this.wait(tourPace.tabHold);
        this.keys(['option','tab']);
        await this.wait(tourPace.release);
        s.commitSwitcher();
        s.announceFront();
        this.keys([]);
        await this.wait(tourPace.result);
      } else {
        await this.move(()=>this.target(file()),'arrow');
        const node=s.windowNodes.get('files'), model=s.windows.find(w=>w.id==='files');
        if(!await this.press(file,()=>{
          s.bring(model);
          s.drag={guided:true,window:true,hero:true,node,model};
        })) { finishTour(this,{restoreButton:true}); return; }
        const initial=s.windowFrame(model), origin={x:this.x,y:this.y};
        await this.wait(tourPace.grab);
        await this.progress(tourPace.pull,f=>{
          this.paint(origin.x+f*40,origin.y,'hand');
          model.freeFrame=s.clampFrame({...initial,left:initial.left+f*40});
          s.placeWindow(model,node);
        });
        this.keys(['shift'],['shift']);
        s.showZones(0,null);
        const from={x:this.x,y:this.y};
        await this.progress(tourPace.glide,f=>{
          const region=s.region();
          const end={x:region.x+region.width*.75,y:region.y+region.height*.5};
          const ease=f<.5?4*f*f*f:1-(-2*f+2)**3/2;
          this.paint(from.x+(end.x-from.x)*ease,from.y+(end.y-from.y)*ease,'hand');
          model.freeFrame=s.clampFrame({...initial,left:initial.left+this.x-origin.x,top:initial.top+this.y-origin.y});
          s.placeWindow(model,node);
          s.pickZone(this.x,this.y,false);
        });
        await this.wait(tourPace.hover);
        s.drag=null;
        this.keys([]);
        s.snap(model);
        announce(t('v10.tourSnapped'));
        await this.wait(tourPace.snapped);
      }
      if(reduce.matches){this.cursor.hidden=true;return;}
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
  ],{duration:2400,easing:'linear'});
  idleHint.animation.finished.then(()=>{ if(idleHint.state==='playing'){ idleHint.state='done'; if(!tour)pointer.hidden=true; } },()=>{});
}
idleHint.timer=setTimeout(playIdleHint,1400);
for(const type of ['pointerdown','keydown','wheel','touchstart'])addEventListener(type,stopIdleHint,{capture:true,passive:true});
addEventListener('scroll',()=>{ if(scrollY>40)stopIdleHint(); },{passive:true});

async function startTour() {
  stopIdleHint();
  if(tour)return;
  clearTimeout(cardTimer);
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
tourControl('pause').addEventListener('click',()=>{ if(tour){tour.paused=!tour.paused;refreshTour();} });
tourControl('close').addEventListener('click',()=>{if(tour)finishTour(tour,{restoreButton:true});});
tourControl('next').addEventListener('click',()=>{
  if(!tour)return;
  tour.apply(tour.step);
  if(tour.step===2){finishTour(tour);return;}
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
