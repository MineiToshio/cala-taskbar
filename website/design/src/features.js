// Site buttons keep their glyph; only the label span changes.
function setButtonLabel(button,text,glyph) {
  const span=button.querySelector('span[data-i18n],span[data-label]');
  if(span){span.textContent=text;if(span.dataset.i18n){delete span.dataset.i18n;span.dataset.label='';}}
  else button.textContent=text;
  if(glyph)button.querySelector('use')?.setAttribute('href','#i-'+glyph);
}
const coarse=matchMedia('(pointer:coarse)');
// v11 Features (brief §6): one outcome per chapter, prompted by one callout anchored to the object to act on.
// The prompt hides when the outcome happens and returns only after a reload or a Show demo.
const chapterDone=new Set();
const chapterPrompts={
  taskbar:()=>({title:coarse.matches?t('v12.holdSafari'):t('v11.trySafari'),anchor:()=>displays.taskbar.nativeBar.querySelector('.bar-app[data-app=browser]')}),
  switcher:()=>({title:t('v11.promptOptionTab'),anchor:()=>document.querySelector('.feature-switcher .switch-keys'),glyph:icon('grid')}),
  zones:()=>({title:coarse.matches?t('v11.promptZonesTouch'):t('v11.promptZones'),anchor:()=>displays.zones.windowNodes.get('files')?.querySelector('.sample-title'),glyph:icon('layers')})
};
const keycapFigure=document.querySelector('.feature-switcher figure');
const switcherCallout=new Callout(keycapFigure);
function chapterCallout(name){ return name==='switcher' ? switcherCallout : displays[name].callout; }
function refreshPrompt(name){
  if(!mountedDisplays[name])return;
  chapterCallout(name).setPrompt(chapterDone.has(name)||chapterRuns.has(name) ? null : chapterPrompts[name]());
}
function chapterOutcome(name){ chapterDone.add(name); refreshPrompt(name); }
function refreshFeatureLabels() {
  for(const button of document.querySelectorAll('[data-demo]')) {
    const running=chapterRuns.has(button.dataset.demo);
    setButtonLabel(button,running?t('v10.stopDemo'):t('v10.showDemo'),running?'stop':'play');
  }
  for(const name of Object.keys(chapterPrompts)) refreshPrompt(name);
}
coarse.addEventListener('change',refreshFeatureLabels);
function prepareChapter(name) {
  const scene=displays[name];
  // Desktop: Notes rests snapped to the left half. Phones keep it as a strip above a wide Documents (v12 fix round #12).
  if (name==='zones' && !scene.small) {
    const notes=scene.windows.find(w=>w.id==='notes');
    notes.snapFrame=[0,0,.5,1];
    const frame=scene.zoneFrame(notes.snapFrame);
    notes.frame={...frame};
    scene.renderWindows();
  }
  if (chapterPrompts[name]) {
    scene.root.addEventListener('cala:outcome',event=>{ if(!chapterRuns.has(name) && event.detail===name) chapterOutcome(name); });
    requestAnimationFrame(()=>refreshPrompt(name));
  }
}
function keycapState(down){
  for(const key of document.querySelectorAll('.feature-switcher .cala-key'))key.toggleAttribute('data-down',down.includes(key.dataset.key));
}
document.querySelector('[data-keycap=tab]').addEventListener('click',()=>{
  const scene=displays.switcher;
  if(!scene.switchState)scene.openSwitcher();
  else {
    const state=scene.switchState;
    state.index=(state.index+1)%scene.switchWindows(state.query||'').length;
    scene.renderSwitcher();
  }
});
document.querySelector('[data-keycap=option]').addEventListener('click',()=>{
  const scene=displays.switcher;
  if(scene.switchState)scene.commitSwitcher();
  else scene.openSwitcher();
});
const chapterRuns=new Map();
// Controls sit above their stage: before showing a result, bring the stage fully into view (one smooth scroll).
function revealChapter(stage,signal) {
  const box=stage.getBoundingClientRect();
  if(box.top>=8 && box.bottom<=innerHeight-8)return Promise.resolve();
  const chapter=stage.closest('.v9-chapter')||stage;
  const whole=chapter.getBoundingClientRect();
  const top=whole.height<=innerHeight-16 ? whole.top+scrollY-Math.max(8,(innerHeight-whole.height)/2) : box.bottom+scrollY-innerHeight+12;
  const behavior=reduce.matches?'instant':'smooth';
  return new Promise(resolve=>{
    if(behavior==='instant'){scrollTo({top,behavior});resolve();return;}
    const done=()=>{clearTimeout(timer);resolve();};
    const timer=setTimeout(done,700);
    addEventListener('scrollend',done,{once:true,signal});
    scrollTo({top,behavior});
  });
}
async function startChapter(name,button) {
  const scene=displays[name];
  if(chapterRuns.has(name)){chapterRuns.get(name).abort.abort();return;}
  const cursor=scene.root.querySelector('.tour-pointer');
  const demo=new Tour(scene,cursor);
  const snapshot=demo.snapshot();
  const saved={order:[...scene.order],anchor:scene.anchor,panelId:scene.panelId,layout:scene.zoneLayout};
  demo.accepted=false;
  if(scene.placement())scene.privatePlacement=structuredClone(scene.placement());
  chapterRuns.set(name,demo);
  chapterDone.delete(name);
  refreshPrompt(name);
  setButtonLabel(button,t('v10.stopDemo'),'stop');
  const handoff=()=>{demo.accepted=true;scene.privatePlacement=null;demo.abort.abort();};
  scene.root.addEventListener('pointerdown',handoff,{signal:demo.abort.signal});
  scene.root.addEventListener('keydown',handoff,{signal:demo.abort.signal});
  const toward=async(resolve,art='arrow')=>{
    if(reduce.matches)return;
    await demo.move(()=>{const node=resolve();return node&&demo.target(node);},art);
  };
  await revealChapter(scene.root,demo.abort.signal);
  // A long smooth scroll can outlast revealChapter's timeout: start only once the page is still.
  for(let still=0,last=scrollY,i=0;still<2&&i<90;i++){await frame();still=scrollY===last?still+1:0;last=scrollY;}
  const rect=scene.root.getBoundingClientRect();
  demo.paint(rect.x+50,Math.min(innerHeight-20,rect.bottom-70),'arrow');
  cursor.hidden=reduce.matches;
  try{
    // v12 pacing (brief §6): the same travel, settle, press and observe beats as the hero tour.
    const settlePress=async()=>{ if(reduce.matches)return; await demo.wait(tourPace.settle); cursor.dataset.pressed=''; await demo.wait(tourPace.press); delete cursor.dataset.pressed; };
    const dragTo=async(resolve,floor,follow)=>{
      if(reduce.matches){const aim=resolve();if(aim)follow?.(aim.x,aim.y);return;}
      const from={x:demo.x,y:demo.y}, first=resolve();
      // No visible target (the strip off-stage or collapsed): skip this leg instead of failing (v12 fix round #8).
      if(!first)return false;
      await demo.progress(dragTime(Math.hypot(first.x-from.x,first.y-from.y),floor),f=>{
        const aim=resolve()||first, e=dragEase(f);
        const x=from.x+(aim.x-from.x)*e, y=from.y+(aim.y-from.y)*e;
        demo.paint(x,y,'hand');follow?.(x,y);
      });
    };
    if(name==='taskbar'){
      const safari=()=>scene.nativeBar.querySelector('[data-app=browser]');
      await toward(safari,'hand');
      scene.preview('browser');
      await demo.wait(tourPace.observeSurface);
      // Sweep both cards (each window peeks forward), then click the second one.
      const ids=scene.windows.filter(w=>w.app==='browser'&&!w.closed).map(w=>w.id);
      for(const id of ids){
        const card=()=>scene.previewPanel.querySelector(`[data-peek=${id}]`);
        await toward(card);
        if(!reduce.matches)scene.peek(id);
        await demo.wait(tourPace.peekSweep);
      }
      await settlePress();
      scene.bring(scene.windows.find(w=>w.id===ids.at(-1)));
    }else if(name==='switcher'){
      // ⌥ down → Tab → Tab → release, shown on the keycaps inside the stage.
      keycapState(['option']);await demo.wait(tourPace.optionToTab);
      keycapState(['option','tab']);scene.openSwitcher();await demo.wait(tourPace.keyTap);keycapState(['option']);
      await demo.wait(tourPace.tabInterval);
      keycapState(['option','tab']);scene.switchState.index=(scene.switchState.index+1)%scene.switchWindows().length;scene.renderSwitcher();await demo.wait(tourPace.keyTap);keycapState(['option']);
      await demo.wait(tourPace.holdRelease);
      keycapState([]);
      scene.commitSwitcher();
    }else if(name==='zones'){
      const model=scene.windows.find(w=>w.id==='files');
      const title=()=>scene.windowNodes.get('files')?.querySelector('.sample-title');
      scene.bring(model);
      await toward(title);
      await settlePress();
      const initial=scene.windowFrame(model), start={x:demo.x,y:demo.y}, node=scene.windowNodes.get(model.id);
      const follow=(x,y)=>{
        const domain=scene.zoneDomain();
        model.snapFrame=null;
        model.frame={...initial,left:Math.max(0,Math.min(domain.width-initial.width,initial.left+x-start.x)),
          top:Math.max(0,Math.min(domain.height-initial.height,initial.top+y-start.y))};
        scene.placeWindow(model,node);
      };
      // Grab, pull 40 px, overlay, pause.
      await demo.wait(tourPace.grabDwell);
      await dragTo(()=>({x:start.x+40,y:start.y}),tourPace.pull,follow);
      scene.showZones(scene.zoneLayout,null);
      await demo.wait(tourPace.overlayPause);
      // To the strip (≥ 1 s), onto Three columns (600 ms), dwell, hold with the toast, leave.
      const visible=node=>node&&demo.target(node);
      const pill=()=>visible(scene.zonePicker.querySelector('.zone-pill'));
      await dragTo(pill,tourPace.stripMove,follow);
      scene.expandPicker();
      const option=()=>scene.zonePicker.querySelector('[data-value="1"]');
      await dragTo(()=>visible(option()),tourPace.stripOption,follow);
      if(visible(option())){scene.startDwell(option());await demo.wait(uiTiming.zoneDwell+10);}
      else scene.chooseLayout(1);
      await demo.wait(tourPace.layoutHold);
      scene.collapsePicker();
      // Glide to the right column (≥ 1.2 s), hold 1 s on it, release.
      const field=scene.zoneDomain();
      const goal=()=>({x:field.left+field.width*5/6,y:Math.min(innerHeight-8,field.top+field.height*.5)});
      await dragTo(goal,tourPace.stripGlide,(x,y)=>{follow(x,y);if(!scene.zonePicker.contains(document.elementFromPoint(x,y)))scene.pickZone(x,y,false);});
      scene.zoneTarget=2;
      scene.paintZones();
      await demo.wait(tourPace.targetHold);
      scene.snap(model);
    }
    await demo.wait(tourPace.observeSurface);
  }catch(error){if(error.name!=='AbortError')throw error;}
  finally{
    demo.abort.abort();
    cursor.hidden=true;
    scene.privatePlacement=null;
    if(!demo.accepted){
      demo.restore(snapshot);
      scene.zoneLayout=saved.layout;
      scene.order=saved.order;
      scene.demoPlacement=false;
      scene.renderBar();
      scene.closeMenu();scene.closePreview();
      if(saved.panelId)scene.openPanel(saved.panelId,saved.anchor);
      else scene.closePanel();
    }
    if(demo.accepted && name==='tray'){scene.renderBar();if(scene.panelId)scene.renderPanel();}
    chapterRuns.delete(name);
    if(name==='switcher')keycapState([]);
    refreshPrompt(name);
    setButtonLabel(button,t('v10.showDemo'),'play');
  }
}
for(const button of document.querySelectorAll('[data-demo]'))button.addEventListener('click',()=>startChapter(button.dataset.demo,button).catch(console.error));
