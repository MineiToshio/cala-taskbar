// brief-v11 §6.4: clean chapters (one callout, one Show demo, no other controls outside the stage), one outcome each
// by mouse, touch and keyboard, the callout hides after the outcome and never covers its target, stage sizes.
const assert=require('node:assert/strict'),fs=require('node:fs'),path=require('node:path');
const {chromium,webkit}=require(process.env.CALA_PLAYWRIGHT_MODULE);
const [url,engine]=process.argv.slice(2);
const html=fs.readFileSync(path.join(__dirname,'..','index.html'),'utf8');
const features=html.slice(html.indexOf('<section id="features"'),html.indexOf('<section id="widgets"'));
for(const attr of ['data-layout-rail','data-snap-side','data-move-downloads','data-try-search','data-taskbar-show','data-auto-hide'])
  assert.ok(!features.includes(attr),attr+' still in Features');
(async()=>{
 const browser=engine==='webkit'?await webkit.launch({executablePath:process.env.CALA_WEBKIT}):await chromium.launch({args:JSON.parse(process.env.CALA_CHROMIUM_ARGS)});
 try{
  const p=await browser.newPage({locale:'en-US',viewport:{width:1440,height:900},hasTouch:true,reducedMotion:'reduce'});
  const errors=[];p.on('pageerror',e=>errors.push(e.message));p.on('console',m=>{if(m.type()==='error')errors.push(m.text())});
  const calloutOf=name=>name==='switcher'?'.feature-switcher figure > .cala-callout':`[data-scene=${name}] .cala-callout`;
  const promptShown=name=>p.evaluate(s=>{const c=document.querySelector(s);return Boolean(c&&!c.hidden);},calloutOf(name));
  const freshAt=async name=>{await p.goto(url+'#feature-'+name);await p.locator(`[data-scene=${name}]`).scrollIntoViewIfNeeded();await p.waitForTimeout(250);};
  // Clutter and layout at 1440.
  await p.goto(url);
  for(const name of ['taskbar','switcher','zones']){
    await p.locator('#feature-'+name).scrollIntoViewIfNeeded();await p.waitForTimeout(200);
    const r=await p.evaluate(name=>{
      const a=document.querySelector('#feature-'+name),stage=a.querySelector('.display');
      const outside=[...a.querySelectorAll('button')].filter(b=>!stage.contains(b)&&!b.matches('[data-demo]')&&!b.closest('.switch-keys'));
      const callouts=[...a.querySelectorAll('.cala-callout')].filter(c=>!c.hidden);
      const s=stage.getBoundingClientRect(),head=a.querySelector('.chapter-copy').getBoundingClientRect();
      return {callouts:callouts.length,demos:a.querySelectorAll('[data-demo]').length,outside:outside.length,keycaps:a.querySelectorAll('.switch-keys .cala-key').length,width:s.width,head:head.height};
    },name);
    assert.equal(r.callouts,1,name+' callouts');assert.equal(r.demos,1);assert.equal(r.outside,0,name+' extra buttons');
    assert.equal(r.keycaps,name==='switcher'?2:0);
    assert.ok(Math.abs(r.width-1240)<=2,name+' stage '+r.width);assert.ok(r.head<=120,name+' header '+r.head);
  }
  console.log(engine,'1440 → un aviso, una demostración, sin más controles; escenarios 1240 px, cabeceras ≤ 120 px');
  const covers=name=>p.evaluate(({sel,name})=>{
    const c=document.querySelector(sel);if(!c||c.hidden)return false;
    const targets={taskbar:()=>displays.taskbar.nativeBar.querySelector('[data-app=browser]'),switcher:()=>document.querySelector('.switch-keys [data-keycap=tab]'),
      zones:()=>displays.zones.windowNodes.get('files').querySelector('.sample-title')};
    const t=targets[name]();const r=t.getBoundingClientRect();const hit=document.elementFromPoint(r.x+r.width/2,r.y+r.height/2);
    return !(hit&&t.contains(hit));
  },{sel:calloutOf(name),name});
  // 2.1 Taskbar: hover Safari → 2 cards; click card 2 → its window is top-most.
  await freshAt('taskbar');assert.equal(await covers('taskbar'),false);
  const safari=p.locator('[data-scene=taskbar] .bar-app[data-app=browser]');await safari.hover();await p.waitForTimeout(120);
  assert.equal(await p.locator('[data-scene=taskbar] .peek-card').count(),2);
  assert.equal(await promptShown('taskbar'),false,'taskbar callout after the outcome');
  const card=p.locator('[data-scene=taskbar] .peek-card').nth(1);const id=await card.getAttribute('data-peek');
  await card.click({position:{x:30,y:40}});
  assert.equal(await p.evaluate(id=>{const n=displays.taskbar.windowNodes.get(id);const r=n.getBoundingClientRect();return n.contains(document.elementFromPoint(r.x+r.width/2,r.y+40));},id),true);
  // 2.2 Option + Tab: Tab ×2 then ⌥ → front is the selected card; and the real keys with focus.
  await freshAt('switcher');assert.equal(await covers('switcher'),false);
  const before=await p.evaluate(()=>displays.switcher.front);
  await p.locator('[data-keycap=tab]').click();await p.locator('[data-keycap=tab]').click();
  const picked=await p.evaluate(()=>{const s=displays.switcher;return s.switchWindows()[s.switchState.index].id;});
  await p.locator('[data-keycap=option]').click();
  assert.equal(await p.evaluate(()=>displays.switcher.front),picked);assert.notEqual(picked,before);
  assert.equal(await promptShown('switcher'),false,'switcher callout after the outcome');
  await freshAt('switcher');await p.locator('[data-scene=switcher]').focus();
  await p.keyboard.down('Alt');await p.keyboard.press('Tab');await p.keyboard.press('Tab');
  const keyPick=await p.evaluate(()=>{const s=displays.switcher;return s.switchWindows()[s.switchState.index].id;});
  await p.keyboard.up('Alt');
  assert.equal(await p.evaluate(()=>displays.switcher.front),keyPick);
  // 2.3 Zones: Shift-drag Documents to the right half → the zone rect; touch: tap title, tap zone; keyboard: Enter, →, Enter.
  const rightZone=()=>p.evaluate(()=>{const s=displays.zones,f=s.zoneFrame([.5,0,.5,1]),root=s.root.getBoundingClientRect(),n=s.windowNodes.get('files').getBoundingClientRect();
    return [n.left-root.left-f.left,n.top-root.top-f.top,n.width-f.width,n.height-f.height].every(v=>Math.abs(v)<=1);});
  await freshAt('zones');assert.equal(await covers('zones'),false);
  const title=await p.locator('[data-scene=zones] [data-window=files] .sample-title').boundingBox();
  const zone=await p.evaluate(()=>{const r=displays.zones.root.getBoundingClientRect();return {x:r.left+r.width*.8,y:r.top+(r.height-48)*.5};});
  await p.mouse.move(title.x+title.width*.5,title.y+12);await p.keyboard.down('Shift');await p.mouse.down();
  await p.mouse.move(zone.x,zone.y,{steps:8});await p.mouse.up();await p.keyboard.up('Shift');await p.waitForTimeout(100);
  assert.ok(await rightZone(),'mouse snap');assert.equal(await promptShown('zones'),false,'zones callout after the outcome');
  await freshAt('zones');
  await p.locator('[data-scene=zones] [data-window=files] .sample-title').tap({position:{x:200,y:12}});
  await p.locator('[data-scene=zones] [data-zone-target="1"]').tap();await p.waitForTimeout(100);
  assert.ok(await rightZone(),'touch snap');
  await freshAt('zones');
  await p.locator('[data-scene=zones] [data-window=files] .sample-title').focus();
  await p.keyboard.press('Enter');await p.keyboard.press('ArrowRight');await p.keyboard.press('Enter');await p.waitForTimeout(100);
  assert.ok(await rightZone(),'keyboard snap');
  console.log(engine,'→ 2.1 vista previa y tarjeta 2 · 2.2 teclas y ⌥Tab real · 2.3 ratón, toque y teclado; avisos ocultos tras cada resultado');
  // Red team #4: at 1280 × 720 chapter 2 (heading, stage and keys) fits one screen.
  await p.setViewportSize({width:1280,height:720});await p.goto(url);
  const fit=await p.evaluate(()=>{const a=document.querySelector('#feature-switcher');const top=a.getBoundingClientRect().top,bottom=a.querySelector('.switch-keys').getBoundingClientRect().bottom;return bottom-top;});
  assert.ok(fit<=720,'chapter 2 at 720: '+fit);
  console.log(engine,'1280×720 → capítulo 2 completo en '+Math.round(fit)+' px');
  for(const w of [390,375]){
    await p.setViewportSize({width:w,height:812});await p.goto(url);
    const r=await p.evaluate(()=>({stages:[...document.querySelectorAll('.features-wrap .display')].map(s=>Math.round(s.getBoundingClientRect().width)),overflow:document.documentElement.scrollWidth-innerWidth}));
    assert.ok(r.stages.every(x=>Math.abs(x-(w-32))<=1),JSON.stringify(r));assert.equal(r.overflow,0);
    console.log(engine,w,'→ escenarios',r.stages.join('/'),'px, sin desbordamiento');
  }
  assert.deepEqual(errors,[]);
 }finally{await browser.close();}
})().catch(e=>{console.error(e);process.exitCode=1});
