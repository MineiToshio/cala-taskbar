const groups = [
  ['day',()=>t('v10.groupDay'),['calendar','mail','tasks']],
  ['dev',()=>t('v10.groupDev'),['claude-codex','projects','servers','docker']],
  ['mac',()=>t('v10.groupMac'),['system','disk','battery','downloads','trash']],
  ['quick',()=>t('v10.groupQuick'),['wifi','bluetooth','volume','brightness','keyboard','user']]
];
const widgetOrder=groups.flatMap(([, ,ids])=>ids);
const tags={
  mail:()=>t('v10.tagMail'),tasks:()=>t('v10.tagTasks'),projects:()=>t('v10.tagProjects'),
  docker:()=>t('v10.tagDocker'),battery:()=>t('v10.tagBattery'),brightness:()=>t('v10.tagBrightness')
};
const placementKeys=['bar','more','hidden'];
const shippedOrder=()=>({bar:[...barDefaults],more:['keyboard','bluetooth','brightness','user','downloads','trash'],hidden:[]});
const initialPlacement=()=>{
  try{
    const saved=JSON.parse(preference('cala-website-tray'));
    const ids=placementKeys.flatMap(key=>saved[key]);
    if(new Set(ids).size===17 && ids.length===17 && ids.every(id=>widgetOrder.includes(id)&&id!=='calendar')
        && Number.isInteger(saved.columns) && saved.columns>=3 && saved.columns<=10 && typeof saved.trayOn==='boolean')return saved;
  }catch{}
  return {
    bar:['wifi','volume','claude-codex','system','servers','projects','battery'],
    more:['keyboard','bluetooth','brightness','disk','docker','tasks','user','downloads','trash'],
    hidden:['mail'],columns:6,trayOn:true
  };
};
const trayPlacement=initialPlacement();
function placeWidget(placement,id,group,index=Infinity){
  if(!placementKeys.includes(group) || id==='calendar' || id==='join' || !widgetById[id])return;
  for(const key of placementKeys)placement[key]=placement[key].filter(item=>item!==id);
  placement[group].splice(index,0,id);
}
function persistPlacement(){setPreference('cala-website-tray',JSON.stringify(trayPlacement));}
function publishPlacement(){
  persistPlacement();
  for(const scene of Object.values(displays)){
    if(scene.placement()!==trayPlacement)continue;
    scene.renderBar();
    if(!trayPlacement.trayOn || scene.panelId==='more'&&!scene.availableMore().length)scene.closePanel();
    else if(scene.panelId)scene.renderPanel();
  }
  if(widgetSheet.open)selectWidget(currentWidget,false,false);
  renderTraySettings();
}
let currentWidget='calendar';
// v12 Widgets (brief §7): a grid of real tray faces, a purpose filter and one sheet per widget.
const widgetGrid=document.querySelector('#widget-grid');
const widgetFilter=document.querySelector('.widget-filter');
const widgetSheet=document.querySelector('#widget-sheet');
const traySheet=document.querySelector('#tray-sheet');
const settings=document.querySelector('#tray-settings');
const settingsCallout=new Callout(settings);
const catalogMode=matchMedia('(max-width:1023px)');
let widgetGroup='all', sheetOpener=null;
const groupOf=id=>groups.find(([, ,ids])=>ids.includes(id));
const filtered=()=>widgetGroup==='all'?widgetOrder:groupOf(widgetOrder.find(id=>groupOf(id)[0]===widgetGroup))[2];
function widgetBenefit(id){
  return id==='calendar'?esc(t('v10.calendarLead')):caption('widget.'+id+'.benefit');
}
// Sample readings tick every 3 s so the grid reads as live data (frozen with reduced motion).
const tickerValues={system:['21%','18%','26%','23%'],'claude-codex':[['63%','31%'],['62%','31%'],['61%','30%']],battery:['72%','72%','71%'],disk:['29%','29%','30%']};
let tick=0;
function tileFace(id){
  if(id==='calendar')return `<span class="face-clock"><time data-tile-clock>${esc(time(new Date(Date.now())))}</time></span>`;
  return displays.widgets.faceBody(id);
}
function tileSummary(id){
  if(id==='calendar')return `<small class="tile-summary">${esc(t('v12.content.meeting'))} · ${a('nowBar')} <span class="tile-join">${a('join')}</span></small>`;
  if(id==='projects')return `<small class="tile-summary">${esc(fill(t('v12.needsReview'),{count:2}))}</small>`;
  return '';
}
function createWidgetList(){
  const focusId=document.activeElement?.dataset?.widget;
  widgetGrid.innerHTML=widgetOrder.map(id=>{
    const tag=tags[id]?tags[id]():'';
    return `<button type="button" class="widget-tile" data-widget="${id}" data-group="${groupOf(id)[0]}" ${['calendar','projects'].includes(id)?'data-featured':''}
      ${tag?`aria-description="${esc(tag)}" title="${esc(tag)}"`:''}><span class="tile-face" aria-hidden="true">${tileFace(id)}</span>
      <span class="tile-name">${widgetName(id)}${tag?` <em class="tile-tag" aria-hidden="true">ⓘ</em>`:''}</span>${tileSummary(id)}</button>`;}).join('');
  applyFilter(false);
  if(focusId)widgetGrid.querySelector(`[data-widget="${focusId}"]`)?.focus({preventScroll:true});
}
function refreshTiles(){
  if(reduce.matches)return;
  tick++;
  for(const [id,values] of Object.entries(tickerValues)){
    const face=widgetGrid.querySelector(`[data-widget="${id}"] .tile-face`);if(!face)continue;
    const value=values[tick%values.length], readings=face.querySelectorAll('.face-reading');
    (Array.isArray(value)?value:[value]).forEach((text,i)=>{if(readings[i])readings[i].textContent=text;});
  }
  const clock=widgetGrid.querySelector('[data-tile-clock]');if(clock)clock.textContent=time(new Date(Date.now()));
}
setInterval(refreshTiles,3000);
function applyFilter(animate=true){
  for(const tab of widgetFilter.querySelectorAll('[data-filter]')){
    const on=tab.dataset.filter===widgetGroup;tab.setAttribute('aria-selected',String(on));tab.tabIndex=on?0:-1;
  }
  for(const tile of widgetGrid.querySelectorAll('[data-widget]')){
    const show=widgetGroup==='all'||tile.dataset.group===widgetGroup;
    tile.hidden=!show;
    if(show&&animate&&!reduce.matches)tile.animate([{opacity:0},{opacity:1}],{duration:160});
  }
}
widgetFilter.addEventListener('click',event=>{const tab=event.target.closest('[data-filter]');if(tab){widgetGroup=tab.dataset.filter;applyFilter();}});
widgetFilter.addEventListener('keydown',event=>{
  if(!['ArrowLeft','ArrowRight','Home','End'].includes(event.key))return;
  event.preventDefault();
  const tabs=[...widgetFilter.querySelectorAll('[data-filter]')],i=tabs.findIndex(tab=>tab.dataset.filter===widgetGroup);
  const next={ArrowLeft:(i+tabs.length-1)%tabs.length,ArrowRight:(i+1)%tabs.length,Home:0,End:tabs.length-1}[event.key];
  widgetGroup=tabs[next].dataset.filter;applyFilter();tabs[next].focus({preventScroll:true});
});
function updateWidget(id){
  currentWidget=id;
  widgetSheet.querySelector('.sheet-face').innerHTML=tileFace(id);
  document.querySelector('#sheet-title').textContent=t('v9.widget.'+id+'.name');
  widgetSheet.querySelector('.sheet-benefit').innerHTML=widgetBenefit(id);
  const needs=t('v9.widget.'+id+'.needs'),tag=tags[id]?tags[id]():'';
  widgetSheet.querySelector('.sheet-needs').textContent=needs?'ⓘ '+needs:tag?'ⓘ '+tag:'';
  widgetSheet.querySelector('.sheet-group').textContent=groupOf(id)[1]();
}
function updateFullSize(){}
function selectWidget(id,stabilize=false,reseed=true){
  if(id==='join')id='calendar';
  if(!widgetOrder.includes(id))return;
  if(!widgetSheet.open){
    sheetOpener=document.activeElement?.closest?.('[data-widget]')?document.activeElement:widgetGrid.querySelector(`[data-widget="${id}"]`);
    widgetSheet.showModal();
    if(!reduce.matches)widgetSheet.animate([{opacity:0,translate:'0 12px'},{opacity:1,translate:'0 0'}],{duration:180,easing:'ease-out'});
  }
  updateWidget(id);
  const scene=displays.widgets;
  scene.catalogActive=id;
  if(id==='calendar' && reseed){
    scene.meeting=dayMeeting(new Date(Date.now()),-5);
    scene.hiddenMeeting=null;
  }
  scene.resize();
  scene.renderBar();
  // The sheet is about this one widget: its face sits on the strip and its panel is always open,
  // wherever the page's sample placement keeps it (Mail is hidden there).
  scene.openPanel(id,id);
  document.querySelector('#sheet-title').focus({preventScroll:true});
}
function stepWidget(delta){
  const list=filtered(),i=list.indexOf(currentWidget);
  selectWidget(list[(i+delta+list.length)%list.length]);
}
widgetGrid.addEventListener('click',event=>{
  const tile=event.target.closest('[data-widget]');
  if(tile){sheetOpener=tile;selectWidget(tile.dataset.widget);}
});
document.querySelector('#sheet-prev').addEventListener('click',()=>stepWidget(-1));
document.querySelector('#sheet-next').addEventListener('click',()=>stepWidget(1));
document.querySelector('#sheet-close').addEventListener('click',()=>widgetSheet.close());
widgetSheet.addEventListener('keydown',event=>{
  if(event.target.closest('.display'))return;
  if(event.key==='ArrowLeft'){event.preventDefault();stepWidget(-1);}
  if(event.key==='ArrowRight'){event.preventDefault();stepWidget(1);}
});
widgetSheet.addEventListener('click',event=>{ if(event.target===widgetSheet)widgetSheet.close(); });
// Esc closes the sheet even when focus is inside its panel (the scene would otherwise only close the panel).
widgetSheet.addEventListener('keydown',event=>{
  if(event.key==='Escape'&&displays.widgets.nativeMenu.hidden){event.preventDefault();event.stopPropagation();widgetSheet.close();}
},true);
widgetSheet.addEventListener('close',()=>{
  displays.widgets.closePanel();
  if(location.hash.startsWith('#widgets?'))history.replaceState({calaHash:'widgets'},'','#widgets');
  (sheetOpener?.isConnected?sheetOpener:widgetGrid.querySelector(`[data-widget="${currentWidget}"]`))?.focus({preventScroll:true});
});
catalogMode.addEventListener('change',()=>{if(widgetSheet.open)selectWidget(currentWidget,false,false);});
// The Settings → Tray sheet: the page's only placement interaction, with a live mini bar.
let traySheetOpener=null;
function openTrayPlacement(){
  traySheetOpener=document.activeElement;
  if(widgetSheet.open)widgetSheet.close();
  if(!traySheet.open){traySheet.showModal();if(!reduce.matches)traySheet.animate([{opacity:0,translate:'0 12px'},{opacity:1,translate:'0 0'}],{duration:180,easing:'ease-out'});}
  renderTraySettings();
  displays.placement.resize();displays.placement.renderBar();
  document.querySelector('#tray-sheet-title').focus({preventScroll:true});
}
document.querySelector('#tray-sheet-open').addEventListener('click',openTrayPlacement);
document.querySelector('#tray-sheet-close').addEventListener('click',()=>traySheet.close());
traySheet.addEventListener('click',event=>{ if(event.target===traySheet)traySheet.close(); });
traySheet.addEventListener('close',()=>{
  if(location.hash==='#widgets-placement')history.replaceState({calaHash:'widgets'},'','#widgets');
  (traySheetOpener?.isConnected?traySheetOpener:document.querySelector('#tray-sheet-open')).focus({preventScroll:true});
});

const slotHeading={bar:'slotBar',more:'slotMore',hidden:'slotHidden'};
const slotMove={bar:'slotToBar',more:'slotToMore',hidden:'slotToHidden'};
const details=new Set(['claude-codex','system','projects','disk','mail','tasks']);
let pickedSlot,slotDrag,slotPress,slotSuppress=false,slotMenuSource;
const handleArt='<svg class="icon" viewBox="0 0 24 24" aria-hidden="true"><path d="M5 7h14M5 12h14M5 17h14"/></svg>';
function renderTraySettings(){
  const active=document.activeElement;
  const activeRow=active?.closest('[data-slot-row]')?.dataset.slotRow;
  const menu=settings.querySelector('.settings-menu');
  const previousMenu=menu && !menu.hidden ? slotMenuSource:null;
  settings.dataset.appearance=displays.hero.root.dataset.appearance;
  settings.innerHTML=`
    <header class="tray-setting-head"><span class="tray-setting-icon">${icon('grid')}</span>
      <div class="grow"><h4>${a('trayPane')}</h4><p>${a('trayCaption')}</p><small>${a(trayPlacement.trayOn?'trayOn':'trayOff')}</small></div>
      ${toggle('trayPane',trayPlacement.trayOn,'tray-enabled')}
    </header>
    <p class="tray-setting-label">${a('trayOrder')}</p><p class="tray-setting-copy">${a('trayDrag')}</p>
    <div class="settings-list">${placementKeys.map(place=>`<section data-slot-group="${place}">
      <h4>${a(slotHeading[place])} <small>${trayPlacement[place].length}</small></h4>
      ${trayPlacement[place].length?trayPlacement[place].map(id=>`<div class="settings-item" data-slot-row="${id}" ${pickedSlot===id?'data-lifted':''}>
        <button type="button" class="settings-handle" aria-label="${a('slotHandle')} · ${widgetName(id)}">${handleArt}</button>
        ${icon(widgetById[id][1])}<span class="grow"><strong>${widgetName(id)}</strong>
        ${place==='hidden' && (id==='mail'||id==='tasks')?`<small>${a(id==='mail'?'mailPaused':'tasksPaused')}</small>`:''}</span>
        ${details.has(id)?`<button class="settings-detail" type="button" data-slot-detail="${id}" aria-label="${widgetName(id)}">${icon('right')}</button>`:''}
      </div>`).join(''):`<p class="settings-empty">${a('slotEmpty')}</p>`}</section>`).join('')}</div>
    <footer class="tray-setting-head tray-stepper">
      <div class="grow"><strong>${a('trayColumns')}</strong><p>${a('trayWidth')}</p></div>
      <output aria-label="${a('trayColumns')}">${trayPlacement.columns}</output>
      <div><button type="button" data-columns="1" aria-label="${a('slotUp')}" ${trayPlacement.columns>=10?'disabled':''}>⌃</button><button type="button" data-columns="-1" aria-label="${a('slotDown')}" ${trayPlacement.columns<=3?'disabled':''}>⌄</button></div>
    </footer>
    <button type="button" class="settings-reset" data-slot-reset>${a('trayReset')}</button>
    <div class="settings-menu native-menu" role="menu" hidden></div>
    <dialog class="settings-reset-dialog native-shell"><form method="dialog"><strong>${a('trayResetTitle')}</strong>
      <p>${a('trayResetMessage')}</p><div class="native-line">
        <button class="button" value="cancel" autofocus>${a('cancel')}</button><button class="button" value="reset">${a('trayResetConfirm')}</button>
      </div></form></dialog>`;
  if(activeRow)settings.querySelector(`[data-slot-row="${activeRow}"] .settings-handle`)?.focus({preventScroll:true});
  if(previousMenu)showSlotMenu(previousMenu);
  const alert=settings.querySelector('dialog');
  alert.addEventListener('close',()=>{
    if(alert.returnValue==='reset'){
      Object.assign(trayPlacement,shippedOrder());
      publishPlacement();
    }
    settings.querySelector('[data-slot-reset]')?.focus({preventScroll:true});
  });
}
function showSlotMenu(id){
  const row=settings.querySelector(`[data-slot-row="${id}"]`);
  if(!row)return;
  const group=row.closest('[data-slot-group]').dataset.slotGroup;
  const i=trayPlacement[group].indexOf(id);
  const menu=settings.querySelector('.settings-menu');
  slotMenuSource=id;
  menu.innerHTML=`<button role="menuitem" type="button" data-slot-step="-1" ${i===0?'disabled':''}>${a('slotUp')}</button>
    <button role="menuitem" type="button" data-slot-step="1" ${i===trayPlacement[group].length-1?'disabled':''}>${a('slotDown')}</button>${divider}
    ${placementKeys.filter(key=>key!==group).map(key=>`<button type="button" role="menuitem" data-slot-to="${key}">${a(slotMove[key])}</button>`).join('')}`;
  menu.hidden=false;
  const bounds=row.getBoundingClientRect();
  menu.style.left=Math.min(innerWidth-menu.offsetWidth-8,bounds.left+42)+'px';
  menu.style.top=Math.min(innerHeight-menu.offsetHeight-8,bounds.top+16)+'px';
  menu.querySelector('button:not(:disabled)')?.focus({preventScroll:true});
}
function closeSlotMenu(){
  settings.querySelector('.settings-menu').hidden=true;
  const handle=slotMenuSource&&settings.querySelector(`[data-slot-row="${slotMenuSource}"] .settings-handle`);
  slotMenuSource=null;
  return handle;
}
function dropSlot(target){
  const region=target?.closest('[data-slot-group]');
  if(!region || !pickedSlot)return;
  const place=region.dataset.slotGroup, before=target.closest('[data-slot-row]')?.dataset.slotRow;
  if(before===pickedSlot)return;
  const index=before?trayPlacement[place].filter(id=>id!==pickedSlot).indexOf(before):Infinity;
  const moved=pickedSlot;
  pickedSlot=null;
  placeWidget(trayPlacement,moved,place,index);
  publishPlacement();
}
settings.addEventListener('contextmenu',event=>{
  const row=event.target.closest('[data-slot-row]');
  if(row){event.preventDefault();showSlotMenu(row.dataset.slotRow);}
});
settings.addEventListener('keydown',event=>{
  const row=event.target.closest('[data-slot-row]');
  if(row && (event.key==='ContextMenu'||(event.key==='F10'&&event.shiftKey))){
    event.preventDefault();showSlotMenu(row.dataset.slotRow);
  }else if(event.key==='Escape'&&slotMenuSource){event.preventDefault();closeSlotMenu()?.focus({preventScroll:true});}
  else if(slotMenuSource&&['ArrowDown','ArrowUp'].includes(event.key)){
    event.preventDefault();
    const nodes=[...settings.querySelectorAll('.settings-menu button:not(:disabled)')];
    nodes[(nodes.indexOf(document.activeElement)+(event.key==='ArrowUp'?nodes.length-1:1))%nodes.length]?.focus({preventScroll:true});
  }
});
settings.addEventListener('pointerdown',event=>{
  const row=event.target.closest('[data-slot-row]'), handle=event.target.closest('.settings-handle');
  if(!row || event.button!==0)return;
  if(event.pointerType==='touch')slotPress=setTimeout(()=>{slotDrag=null;slotSuppress=true;showSlotMenu(row.dataset.slotRow);},500);
  if(handle)slotDrag={handle,id:row.dataset.slotRow,x:event.clientX,y:event.clientY,pointer:event.pointerId};
});
settings.addEventListener('pointermove',event=>{
  if(!slotDrag || slotDrag.pointer!==event.pointerId)return;
  if(!slotDrag.moved && Math.hypot(event.clientX-slotDrag.x,event.clientY-slotDrag.y)<5)return;
  clearTimeout(slotPress);
  if(!slotDrag.moved){slotDrag.moved=true;slotDrag.handle.setPointerCapture(event.pointerId);}
  pickedSlot=slotDrag.id;
  const target=document.elementFromPoint(event.clientX,event.clientY)?.closest('[data-slot-row],[data-slot-group]');
  settings.querySelector('[data-insertion]')?.removeAttribute('data-insertion');
  target?.setAttribute('data-insertion','');
});
settings.addEventListener('pointerup',event=>{
  clearTimeout(slotPress);
  if(slotDrag?.moved){
    slotSuppress=true;
    dropSlot(document.elementFromPoint(event.clientX,event.clientY));
    settings.querySelector('[data-insertion]')?.removeAttribute('data-insertion');
    setTimeout(()=>slotSuppress=false,0);
  }
  slotDrag=null;
});
settings.addEventListener('pointercancel',()=>{
  clearTimeout(slotPress);slotDrag=null;pickedSlot=null;slotSuppress=false;
  settings.querySelector('[data-insertion]')?.removeAttribute('data-insertion');
});
settings.addEventListener('click',event=>{
  if(slotSuppress){slotSuppress=false;return;}
  const button=event.target.closest('button');
  if(button?.matches('[data-slot-step],[data-slot-to]')){
    const id=slotMenuSource;
    const group=placementKeys.find(key=>trayPlacement[key].includes(id));
    const index=trayPlacement[group].indexOf(id);
    closeSlotMenu();
    placeWidget(trayPlacement,id,button.dataset.slotTo||group,button.dataset.slotTo?Infinity:index+Number(button.dataset.slotStep));
    publishPlacement();
    settings.querySelector(`[data-slot-row="${id}"] .settings-handle`)?.focus({preventScroll:true});
    return;
  }
  if(slotMenuSource&&!event.target.closest('.settings-menu'))closeSlotMenu();
  if(button?.matches('[data-slot-reset]')){
    settings.querySelector('dialog').showModal();
  } else if(button?.matches('[data-value=tray-enabled]')){
    trayPlacement.trayOn=!trayPlacement.trayOn;publishPlacement();settings.querySelector('[data-value=tray-enabled]').focus({preventScroll:true});
  } else if(button?.matches('[data-columns]')){
    trayPlacement.columns+=+button.dataset.columns;publishPlacement();
    settings.querySelector(`[data-columns="${button.dataset.columns}"]:not(:disabled)`)?.focus({preventScroll:true});
  } else if(button?.matches('[data-slot-detail]')){
    settingsCallout.show({title:fill(t('v11.settingsTitle'),{name:t('v9.widget.'+button.dataset.slotDetail+'.name')}),anchor:button,glyph:icon('gear')});
  } else if(pickedSlot){
    const already=button?.closest('[data-slot-row]')?.dataset.slotRow===pickedSlot;
    if(already){pickedSlot=null;renderTraySettings();}
    else dropSlot(event.target);
  } else if(button?.matches('.settings-handle')){
    pickedSlot=button.closest('[data-slot-row]').dataset.slotRow; renderTraySettings();
  }
});

// v12 Permissions (brief §9.1): one chip at a time, one sentence, a With / Without mini demo and a closed disclosure.
const permSentence={access:()=>t('accessPurpose'),record:()=>t('v12.permRecord'),calendar:()=>t('calendarPurpose'),location:()=>t('locationPurpose'),bluetooth:()=>t('bluetoothPurpose'),finder:()=>t('finderPurpose'),notifications:()=>t('v12.permNotifications')};
const permWithout={access:()=>t('v12.accessOff'),record:()=>t('recordWithout'),calendar:()=>t('calendarWithout'),location:()=>t('locationWithout'),bluetooth:()=>t('bluetoothWithout'),finder:()=>t('finderWithout'),notifications:()=>t('notificationsWithout')};
let permCurrent='access',permState='with';
const permPicker=document.querySelector('.perm-picker'),permDemo=document.querySelector('#perm-demo');
function permDemoMarkup(id,on){
  const hint=`<p class="perm-hint">${esc(permWithout[id]())}</p>`;
  switch(id){
    case 'access': return on?`<div class="perm-desk"><i class="perm-zone"></i><i class="perm-zone"></i><span class="perm-window perm-snapped"></span></div>`:`<div class="perm-desk"><span class="perm-window"></span></div><p class="perm-callout"><b>${esc(t('v12.accessOff'))}</b> <em>${esc(t('v11.demoTag'))}</em></p>`;
    case 'record': return `<div class="peek-card perm-peek"><div class="peek-title">${appImage('browser')}<span class="grow ellipsis">${esc(t('v12.content.safari1.title'))}</span></div>${on?'<div class="window-thumb perm-thumb"><span></span></div>':`<div class="perm-thumb-off">${appImage('browser')}</div>`}</div>`+(on?'':hint);
    case 'calendar': return on?`<div class="perm-agenda"><b>${esc(t('v12.content.meeting'))}</b><small>${a('now')}</small></div><div class="perm-agenda"><b>${esc(t('v12.content.notes.other1'))}</b><small>${a('tomorrow')}</small></div>`:`<div class="perm-agenda"><small>${a('noCalendarEvents')}</small></div>`+hint;
    case 'location': return on?`<div class="perm-line">${icon('wifi')}<b>Studio Network</b></div>`:`<div class="perm-line">${icon('wifi')}<b>—</b></div>`+hint;
    case 'bluetooth': return on?`<div class="perm-line">${icon('bluetooth')}<b>Studio Headphones</b></div><div class="perm-line">${icon('bluetooth')}<b>Magic Keyboard</b></div>`:hint;
    case 'finder': return `<div class="perm-line">${icon('trash')}<b>${on?esc(label('trashCount',{count:4})):a('trash')}</b></div>`+(on?'':hint);
    default: return on?`<div class="perm-banner">${icon('bell')}<span><b>Cala</b><small>${esc(t('v12.quotaBanner'))}</small></span><em>${esc(t('v11.demoTag'))}</em></div>`:hint;
  }
}
function renderPermission(){
  for(const chip of permPicker.querySelectorAll('[data-perm]')){const on=chip.dataset.perm===permCurrent;chip.setAttribute('aria-selected',String(on));chip.tabIndex=on?0:-1;}
  document.querySelector('#perm-sentence').textContent=permSentence[permCurrent]();
  for(const b of document.querySelectorAll('[data-perm-state]'))b.setAttribute('aria-checked',String(b.dataset.permState===permState));
  permDemo.innerHTML=permDemoMarkup(permCurrent,permState==='with');
  permDemo.dataset.perm=permCurrent;permDemo.dataset.state=permState;
  // Screen Recording "With": the same live thumbnail the previews draw, from the hero's Safari window.
  const thumbSlot=permDemo.querySelector('.perm-thumb'),safari=displays.hero.windows.find(w=>w.app==='browser');
  if(thumbSlot&&safari){const thumb=displays.hero.thumbnail(safari,140,.62);thumb.classList.add('perm-thumb');thumbSlot.replaceWith(thumb);}
  if(permCurrent==='finder'){finderAllowed=permState==='with';for(const scene of Object.values(mountedDisplays))if(scene.panelId==='trash')scene.renderPanel();}
}
permPicker.addEventListener('click',event=>{const chip=event.target.closest('[data-perm]');if(chip){permCurrent=chip.dataset.perm;permState='with';renderPermission();}});
permPicker.addEventListener('keydown',event=>{
  if(!['ArrowLeft','ArrowRight','Home','End'].includes(event.key))return;event.preventDefault();
  const chips=[...permPicker.querySelectorAll('[data-perm]')],i=chips.findIndex(c=>c.dataset.perm===permCurrent);
  const next={ArrowLeft:(i+chips.length-1)%chips.length,ArrowRight:(i+1)%chips.length,Home:0,End:chips.length-1}[event.key];
  permCurrent=chips[next].dataset.perm;permState='with';renderPermission();chips[next].focus({preventScroll:true});
});
document.querySelector('.perm-toggle').addEventListener('click',event=>{const b=event.target.closest('[data-perm-state]');if(b){permState=b.dataset.permState;renderPermission();}});
document.querySelector('.perm-disclosure').addEventListener('click',event=>{
  const b=event.currentTarget,open=b.getAttribute('aria-expanded')!=='true';
  b.setAttribute('aria-expanded',String(open));document.querySelector('#perm-asks').hidden=!open;
});
// v12 Privacy (brief §9.2): four one-line rows that expand to their "how to turn it off" line.
for(const button of document.querySelectorAll('.privacy-row > button')){
  button.addEventListener('click',()=>{
    const open=button.getAttribute('aria-expanded')!=='true';
    button.setAttribute('aria-expanded',String(open));
    document.getElementById(button.getAttribute('aria-controls')).hidden=!open;
    const glyph=button.querySelector('.icon');
    if(open&&!reduce.matches)glyph.animate([{translate:'0 0'},{translate:'0 -2px'},{translate:'0 0'}],{duration:260,easing:'ease-out'});
  });
}
renderPermission();
// Click with a mouse, tap on a touch screen.
const coarsePointer=matchMedia('(hover: none) and (pointer: coarse)');
function refreshWidgetsIntro(){document.querySelector('#widgets-intro').textContent=t(coarsePointer.matches?'v12.widgetsIntro':'v12.widgetsIntroClick');}
coarsePointer.addEventListener('change',refreshWidgetsIntro);
refreshWidgetsIntro();
