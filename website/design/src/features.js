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
  taskbar:()=>({title:coarse.matches?t('v11.tapSafari'):t('v11.trySafari'),anchor:()=>displays.taskbar.nativeBar.querySelector('.bar-app[data-app=browser]')}),
  switcher:()=>({title:t('v11.promptOptionTab'),anchor:()=>document.querySelector('.feature-switcher .switch-keys'),glyph:icon('grid')}),
  zones:()=>({title:coarse.matches?t('v11.promptZonesTouch'):t('v11.promptZones'),anchor:()=>displays.zones.windowNodes.get('files')?.querySelector('.sample-title'),glyph:icon('layers')}),
  tray:()=>({title:coarse.matches?t('v11.promptTrayTouch'):t('v11.promptTray'),anchor:()=>displays.tray.flyout.querySelector('.more-grid [data-face=downloads]'),below:true,glyph:icon('download-circle')})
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
  updateDownloadsControls();
  for(const button of document.querySelectorAll('[data-demo]')) {
    const running=chapterRuns.has(button.dataset.demo);
    setButtonLabel(button,running?t('v10.stopDemo'):t('v10.showDemo'),running?'stop':'play');
  }
  for(const name of Object.keys(chapterPrompts)) refreshPrompt(name);
}
coarse.addEventListener('change',refreshFeatureLabels);
function prepareChapter(name) {
  const scene=displays[name];
  if (['tray','placement'].includes(name) && scene.availableMore().length) scene.openPanel('more','more');
  if (name==='zones') {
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
function updateDownloadsControls() {
  for(const button of document.querySelectorAll('[data-move-downloads]')){
    const onBar=trayPlacement.bar.includes('downloads') && trayPlacement.trayOn;
    setButtonLabel(button,onBar?t('v10.moveDownloadsMore'):t('v10.moveDownloadsBar'));
  }
}
function moveViaMenu(scene,id,to,delay=400){
  const inMore=to==='bar';
  if(inMore && scene.panelId!=='more')scene.openPanel('more','more');
  const anchor=inMore?scene.flyout.querySelector(`[data-face="${id}"]`):scene.nativeBar.querySelector(`[data-face="${id}"]`);
  if(!anchor){scene.placeFace(id,to);updateDownloadsControls();return;}
  scene.itemMenu(id,anchor,null,inMore);
  const pending=scene.nativeMenu.querySelector('[data-menu-index="0"]');
  setTimeout(()=>{
    if(pending?.isConnected&&!scene.nativeMenu.hidden)pending.click();
    updateDownloadsControls();
  },reduce.matches?0:delay);
}
document.addEventListener('click',event=>{
  const button=event.target.closest('[data-move-downloads]');
  if(!button)return;
  const scene=displays[button.dataset.moveDownloads];
  moveViaMenu(scene,'downloads',scene.visibleFaces().includes('downloads')?'more':'bar');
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
  const rect=scene.root.getBoundingClientRect();
  demo.paint(rect.x+50,Math.min(innerHeight-20,rect.bottom-70),'arrow');
  cursor.hidden=reduce.matches;
  try{
    if(name==='taskbar'){
      const safari=()=>scene.nativeBar.querySelector('[data-app=browser]');
      await toward(safari,'hand');
      scene.preview('browser');
      await demo.wait(uiTiming.previewOpen+200);
      // Sweep both cards (each window peeks forward), then click Component Library.
      for(const id of ['studio','library']){
        const card=()=>scene.previewPanel.querySelector(`[data-peek=${id}]`);
        await toward(card);
        if(!reduce.matches)scene.peek(id);
        await demo.wait(500);
      }
      scene.bring(scene.windows.find(w=>w.id==='library'));
    }else if(name==='switcher'){
      // ⌥ down → Tab ×2 → release, shown on the keycaps under the stage.
      keycapState(['option']);await demo.wait(350);
      keycapState(['option','tab']);scene.openSwitcher();await demo.wait(160);keycapState(['option']);
      await demo.wait(700);
      keycapState(['option','tab']);scene.switchState.index=(scene.switchState.index+1)%scene.switchWindows().length;scene.renderSwitcher();await demo.wait(160);keycapState(['option']);
      await demo.wait(700);
      keycapState([]);
      scene.commitSwitcher();
    }else if(name==='zones'){
      const model=scene.windows.find(w=>w.id==='files');
      const title=()=>scene.windowNodes.get('files')?.querySelector('.sample-title');
      scene.bring(model);
      await toward(title);
      const initial=scene.windowFrame(model), start={x:demo.x,y:demo.y}, node=scene.windowNodes.get(model.id);
      const follow=(x,y)=>{
        const domain=scene.zoneDomain();
        model.snapFrame=null;
        model.frame={...initial,left:Math.max(0,Math.min(domain.width-initial.width,initial.left+x-start.x)),
          top:Math.max(0,Math.min(domain.height-initial.height,initial.top+y-start.y))};
        scene.placeWindow(model,node);
      };
      scene.showZones(scene.zoneLayout,null);
      const pill=()=>demo.target(scene.zonePicker.querySelector('.zone-pill'));
      if(!reduce.matches) await demo.move(pill,'hand',follow);

      scene.expandPicker();
      const option=()=>scene.zonePicker.querySelector('[data-value="1"]');
      if(!reduce.matches)await demo.move(()=>option()&&demo.target(option()),'hand',follow);
      if(option()){scene.startDwell(option());await demo.wait(uiTiming.zoneDwell+10);}
      else scene.chooseLayout(1);
      scene.collapsePicker();
      const field=scene.zoneDomain();
      if(!reduce.matches)await demo.move(()=>({x:field.left+field.width*5/6,y:Math.min(innerHeight-8,field.top+field.height*.5)}),'hand',follow);
      scene.zoneTarget=2;
      scene.paintZones();
      scene.snap(model);
    }else{
      scene.openPanel('more','more');
      const target=()=>scene.flyout.querySelector('[data-face=downloads]');
      await toward(target,'hand');
      if(target()){
        scene.itemMenu('downloads',target(),null,true);
        await demo.wait(400);
        scene.closeMenu();
        scene.demoPlacement=true;
        scene.placeFace('downloads','bar');
      }
    }
    await demo.wait(950);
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
