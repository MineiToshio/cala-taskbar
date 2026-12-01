const path=require('node:path'),fs=require('node:fs');
const {chromium}=require(process.env.CALA_PLAYWRIGHT_MODULE);
const [url,dir]=process.argv.slice(2);

(async()=>{
 const browser=await chromium.launch({args:JSON.parse(process.env.CALA_CHROMIUM_ARGS)});
 try{
  fs.mkdirSync(dir,{recursive:true});
  const page=await browser.newPage({locale:"en-US",viewport:{width:1440,height:900},reducedMotion:'reduce'});
  const errors=[];page.on('pageerror',e=>errors.push(e.message));
  await page.clock.install({time:new Date('2026-11-30T16:00:00Z')});
  const capture=(sel,name)=>page.locator(sel).screenshot({path:path.join(dir,name+'.png'),timeout:8000});
  let count=0;
  for(const scheme of ['dark','light']){
   await page.emulateMedia({colorScheme:scheme});await page.goto(url+'?refs='+scheme);
   await page.evaluate(()=>{selectWidget('calendar');prepareChapter('tray');prepareChapter('zones');prepareChapter('switcher');void displays.taskbar;});
   await capture('#widget-display .flyout','tray-calendar-join-'+scheme);count++;
   await capture('[data-scene=tray] .flyout','tray-more-'+scheme);count++;
   await capture('[data-scene=switcher] .switcher','switcher-'+scheme);count++;
   await page.evaluate(()=>displays.switcher.query('no'));
   await capture('[data-scene=switcher] .switcher','switcher-search-'+scheme);count++;
   await page.evaluate(()=>displays.taskbar.preview('browser'));
   await capture('[data-scene=taskbar] .preview-panel','window-preview-'+scheme);count++;
   await page.evaluate(()=>displays.zones.showZones(2,1));
   await capture('[data-scene=zones] .zone-overlay','zones-overlay-'+scheme);count++;
   await capture('[data-scene=zones] .zone-picker','zones-layout-pill-'+scheme);count++;
   await page.evaluate(()=>{displays.zones.expandPicker();displays.zones.startDwell(displays.zones.zonePicker.querySelector('[data-value="1"]'));clearTimeout(displays.zones.dwell);});
   await capture('[data-scene=zones] .zone-picker','zones-layout-picker-'+scheme);count++;
   for(const [id,file] of Object.entries({wifi:'wifi',volume:'volume','claude-codex':'quotas',disk:'disk',servers:'local-servers',projects:'projects',
     battery:'battery',keyboard:'keyboard',bluetooth:'bluetooth',brightness:'brightness',user:'profiles',downloads:'downloads',
     mail:'mail',tasks:'tasks',trash:'trash',calendar:'calendar'})){
     await page.evaluate(id=>{selectWidget(id);if(displays.widgets.flyout.hidden)displays.widgets.openPanel(id,'more',{fromMore:true});},id);
     await capture('#widget-display .flyout','tray-'+file+'-'+scheme);count++;
   }
   await page.evaluate(()=>selectWidget('system'));
   for(const [metric,name] of [['processor','cpu'],['memory','memory'],['energy','energy']]){
     await page.evaluate(metric=>{const s=displays.widgets;s.sample.metric=metric;s.renderPanel();},metric);
     await capture('#widget-display .flyout','system-'+name+'-'+scheme);count++;
   }
   await page.evaluate(()=>displays.widgets.openPanel('system-details','system'));
   await capture('#widget-display .flyout','system-details-'+scheme);count++;
   await page.evaluate(()=>selectWidget('docker'));
   for(const tab of ['containers','images','volumes']){
     await page.evaluate(tab=>{displays.widgets.sample.dockerTab=tab;displays.widgets.renderPanel();},tab);
     await capture('#widget-display .flyout','tray-docker-'+tab+'-'+scheme);count++;
   }
   await page.locator('#tray-disclosure').click();
   await capture('#tray-settings','settings-tray-all-'+scheme);count++;
   await page.evaluate(()=>{
     for(const id of ['mail','tasks']){placeWidget(trayPlacement,id,'more');}
     const tray=displays.tray;tray.renderBar();tray.openPanel('more','more');
   });
   await capture('[data-scene=tray] .flyout','tray-more-with-mail-'+scheme);count++;
   await page.evaluate(()=>{
     localStorage.removeItem('cala-website-tray');
     applyTheme('system',false);
   });
   await capture('[data-scene=hero] .native-bar','bar-system-'+scheme);count++;
  }
  for(const id of ['graphite','midnight','ocean','sunset','forest','lavender','candy','snow']){
    await page.evaluate(id=>applyTheme(id,false),id);
    await capture('[data-scene=hero] .native-bar','bar-'+id);count++;
  }
  if(errors.length)throw Error(errors.join('\n'));
  console.log(count+' capturas de réplicas comparables con REF');
 }finally{await browser.close();}
})().catch(e=>{console.error(e);process.exitCode=1});
