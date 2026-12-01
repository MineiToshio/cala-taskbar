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
  selectWidget(currentWidget,false,false);
  renderTraySettings();
  updateDownloadsControls();
}
let currentWidget='calendar';
const catalogMode=matchMedia('(max-width:1023px)');
const widgetList=document.querySelector('#widget-list');
const visor=document.querySelector('#catalog-visor');
const visorMount=document.querySelector('#visor-mount');
const hideWidgetNote=document.querySelector('#hidden-widget');
const widgetFull=document.querySelector('#widget-full');
const widgetDialog=document.querySelector('#widget-dialog');
const settings=document.querySelector('#tray-settings');
const disclosure=document.querySelector('#tray-disclosure');
const settingsCallout=new Callout(settings);

function widgetBenefit(id){
  return id==='calendar'?esc(t('v10.calendarLead')):caption('widget.'+id+'.benefit');
}
function createWidgetList(){
  const focusId=document.activeElement?.dataset.widget;
  if(!widgetDialog.open)visorMount.append(visor);
  widgetList.setAttribute('role',catalogMode.matches?'presentation':'tablist');
  if(catalogMode.matches)widgetList.removeAttribute('aria-orientation');
  else widgetList.setAttribute('aria-orientation','vertical');
  widgetList.innerHTML=groups.map(([key,name,ids])=>`<div class="catalog-group" id="widget-group-${key}" role="presentation">
    <p class="widget-group">${esc(name())}</p>
    ${ids.map(id=>`<div class="widget-entry" role="presentation">
      <h3 role="presentation"><button type="button" id="widget-tab-${id}" data-widget="${id}" ${catalogMode.matches?`aria-controls="widget-region-${id}"`:'role="tab" aria-controls="catalog-visor"'}>
        ${icon(widgetById[id][1])}<strong class="widget-name">${widgetName(id)}</strong><small class="widget-benefit">${widgetBenefit(id)}</small>${tags[id]?`<em>${esc(tags[id]())}</em>`:''}</button></h3>
      <div class="widget-region" id="widget-region-${id}" role="region" aria-labelledby="widget-tab-${id}" hidden></div>
    </div>`).join('')}</div>`).join('');
  document.querySelector('.widget-highlights').innerHTML=['calendar','projects','claude-codex','system'].map(id=>
    `<button class="button" type="button" data-highlight="${id}">${icon(widgetById[id][1])} ${id==='calendar'?esc(t('v10.calendarJoin')):widgetName(id)}</button>`).join('');
  if(focusId)document.getElementById('widget-tab-'+focusId)?.focus({preventScroll:true});
}
function updateWidget(id){
  currentWidget=id;
  const accordion=catalogMode.matches;
  for(const button of widgetList.querySelectorAll('[data-widget]')){
    const active=button.dataset.widget===id;
    button.setAttribute(accordion?'aria-expanded':'aria-selected',String(active));
    button.toggleAttribute('data-selected',active);
    button.tabIndex=accordion||active?0:-1;
    button.closest('h3').nextElementSibling.hidden=!accordion||!active;
  }
  for(const item of document.querySelectorAll('[data-highlight]'))item.setAttribute('aria-pressed',String(item.dataset.highlight===id));
  visor.setAttribute('role',accordion?'group':'tabpanel');
  visor.setAttribute('aria-labelledby','widget-tab-'+id);
  const mount=accordion?document.getElementById('widget-region-'+id):visorMount;
  if(!widgetDialog.open && mount && visor.parentElement!==mount)mount.append(visor);
  const requirement=t('v9.widget.'+id+'.needs');
  document.querySelector('#widget-caption').textContent=requirement||t('normal');
}
function updateFullSize(scene){
  const id=currentWidget;
  widgetFull.hidden=!catalogMode.matches || trayPlacement.hidden.includes(id) || !trayPlacement.trayOn
    || widgetById[id][2]*.8<=scene.root.getBoundingClientRect().width;
}
function selectWidget(id,stabilize=false,reseed=true){
  if(id==='join')id='calendar';
  if(!widgetOrder.includes(id))return;
  const button=document.getElementById('widget-tab-'+id);
  const originalTop=stabilize && button ? button.getBoundingClientRect().top : null;
  updateWidget(id);
  const scene=displays.widgets;
  scene.catalogActive=id;
  if(id==='calendar' && reseed){
    scene.meeting=dayMeeting(new Date(Date.now()),-5);
    scene.hiddenMeeting=null;
  }
  scene.resize();
  scene.renderBar();
  const hidden=id!=='calendar' && trayPlacement.hidden.includes(id);
  hideWidgetNote.hidden=!hidden;
  updateFullSize(scene);
  if(hidden || !trayPlacement.trayOn)scene.closePanel();
  else{
    const inMore=id!=='calendar' && trayPlacement.more.includes(id);
    scene.openPanel(id,inMore?'more':id,{fromMore:inMore});
  }
  if(originalTop!==null && catalogMode.matches)requestAnimationFrame(()=>requestAnimationFrame(()=>{
    const residual=button.getBoundingClientRect().top-originalTop;
    if(Math.abs(residual)>1)window.scrollBy({top:residual,behavior:'instant'});
  }));
}
widgetList.addEventListener('click',event=>{
  const row=event.target.closest('[data-widget]');
  if(row){row.focus({preventScroll:true});selectWidget(row.dataset.widget,true);}
});
widgetList.addEventListener('keydown',event=>{
  if(catalogMode.matches || !['ArrowDown','ArrowUp','Home','End'].includes(event.key))return;
  event.preventDefault();
  const current=widgetOrder.indexOf(currentWidget);
  const next={Home:0,End:widgetOrder.length-1,ArrowDown:(current+1)%widgetOrder.length,ArrowUp:(current+widgetOrder.length-1)%widgetOrder.length}[event.key];
  selectWidget(widgetOrder[next]);
  document.getElementById('widget-tab-'+widgetOrder[next]).focus({preventScroll:true});
});
document.querySelector('.widget-highlights').addEventListener('click',event=>{
  const button=event.target.closest('[data-highlight]');
  if(button)selectWidget(button.dataset.highlight);
});
catalogMode.addEventListener('change',()=>{createWidgetList();selectWidget(currentWidget,false,false);});
document.querySelector('#show-hidden').addEventListener('click',()=>{
  placeWidget(trayPlacement,currentWidget,'more');publishPlacement();
  document.getElementById('widget-tab-'+currentWidget).focus({preventScroll:true});
});
widgetFull.addEventListener('click',()=>{
  widgetDialog.showModal();
  widgetDialog.querySelector('.widget-full-stage').append(displays.widgets.root);
  displays.widgets.resize();
});
document.querySelector('#widget-full-close').addEventListener('click',()=>widgetDialog.close());
widgetDialog.addEventListener('close',()=>{
  visor.prepend(displays.widgets.root);
  displays.widgets.resize();
  widgetFull.focus({preventScroll:true});
});
document.querySelector('#move-disk-more').addEventListener('click',()=>{
  const scene=displays.placement;
  if(trayPlacement.bar.includes('disk'))moveViaMenu(scene,'disk','more');
  else if(!trayPlacement.more.includes('disk'))scene.placeFace('disk','more');
  prepareChapter('placement');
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
function openTrayPlacement(){
  if(settings.hidden){settings.hidden=false;disclosure.setAttribute('aria-expanded','true');}
  pageNavigate(document.querySelector('#widgets-placement'),{focus:true,hash:'widgets-placement'});
}
disclosure.addEventListener('click',()=>{
  settings.hidden=!settings.hidden;
  disclosure.setAttribute('aria-expanded',String(!settings.hidden));
});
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
