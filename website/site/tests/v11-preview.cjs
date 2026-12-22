const {gotoHome}=require('./_v12lib.cjs');
// brief-v11 §2: hover window previews in every bar with app icons (hero, taskbar, switcher, zones).
// 0.05 s to appear, 4 px above the bar, centred (or clamped 8 px), 0.30 s grace with a 6/14 px bridge,
// peek on card hover, and a click on an icon hides the preview before acting on the app.
const assert=require('node:assert/strict');
const {chromium,webkit}=require(process.env.CALA_PLAYWRIGHT_MODULE);
const [url,engine]=process.argv.slice(2);
(async()=>{
 const browser=engine==='webkit'?await webkit.launch({executablePath:process.env.CALA_WEBKIT}):await chromium.launch({args:JSON.parse(process.env.CALA_CHROMIUM_ARGS)});
 try{
  const page=await browser.newPage({locale:'en-US',viewport:{width:1440,height:900}});
  // Advance the browser timers explicitly so load cannot move a sample past its deadline.
  await page.clock.install({time:new Date('2026-12-01T00:00:00Z')});
  await page.clock.pauseAt(new Date('2026-12-01T00:01:00Z'));
  const errors=[];page.on('pageerror',e=>errors.push(e.message));page.on('console',m=>{if(m.type()==='error')errors.push(m.text())});
  for(const [scene,appId] of [['hero','browser'],['taskbar','browser'],['switcher','browser'],['zones','notes']]){
   await gotoHome(page,url);
   if(scene!=='hero')await page.locator(`[data-scene=${scene}]`).scrollIntoViewIfNeeded();
   await page.clock.runFor(150);
   const sel=`[data-scene=${scene}]`;
   const icon=page.locator(`${sel} .bar-app[data-app=${appId}]`);
   const box=await icon.boundingBox();
   await page.mouse.move(box.x+box.width/2,box.y+box.height/2);
   await page.clock.runFor(60);
   const geo=await page.evaluate(([sel,appId])=>{
     const s=displays[document.querySelector(sel).dataset.scene],p=s.previewPanel,bar=s.nativeBar.getBoundingClientRect(),i=s.nativeBar.querySelector(`[data-app=${appId}]`).getBoundingClientRect();
     const r=p.getBoundingClientRect(),field=s.name==='hero'?s.region():s.root.getBoundingClientRect();
     return {visible:!p.hidden,gap:bar.top-r.bottom,centre:Math.abs((r.left+r.width/2)-(i.left+i.width/2)),clampedLeft:Math.abs(r.left-field.left-8),clampedRight:Math.abs(field.right-8-r.right),cards:p.querySelectorAll('.peek-card').length};
   },[sel,appId]);
   assert.ok(geo.visible,scene+' preview after 60 ms');
   assert.ok(Math.abs(geo.gap-4)<=1,scene+' gap '+geo.gap);
   assert.ok(geo.centre<=1||geo.clampedLeft<=1||geo.clampedRight<=1,scene+' centring '+JSON.stringify(geo));
   // Through the bridge into the panel: it stays open.
   const panel=await page.locator(`${sel} .preview-panel`).boundingBox();
   await page.mouse.move(box.x+box.width/2,box.y-2,{steps:2});await page.mouse.move(box.x+box.width/2,panel.y+panel.height-6,{steps:3});
   await page.clock.runFor(400);
   assert.ok(await page.locator(`${sel} .preview-panel`).isVisible(),scene+' bridge');
   // Card hover peeks its window to the top; leaving restores the original front.
   // A minimized window cannot peek (macOS cannot draw it); hover the second card that can.
   const peekable=await page.evaluate(sel=>{const s=displays[document.querySelector(sel).dataset.scene];return [...s.previewPanel.querySelectorAll('.peek-card')].map(c=>c.dataset.peek).filter(id=>!s.windows.find(w=>w.id===id).minimized);},sel);
   const card=page.locator(`${sel} .peek-card[data-peek="${peekable[Math.min(1,peekable.length-1)]}"]`);
   const peekId=await card.getAttribute('data-peek');
   const before=await page.evaluate(sel=>displays[document.querySelector(sel).dataset.scene].front,sel);
   const cb=await card.boundingBox();await page.mouse.move(cb.x+cb.width/2,cb.y+cb.height/2);await page.clock.runFor(50+40);
   const top=await page.evaluate(([sel,id])=>{const s=displays[document.querySelector(sel).dataset.scene];const nodes=[...s.windowNodes.values()].filter(n=>!n.hidden);const max=Math.max(...nodes.map(n=>+n.style.zIndex));return s.windowNodes.get(id)?.style.zIndex==String(max);},[sel,peekId]);
   assert.ok(top,scene+' peek '+peekId);
   await page.mouse.move(box.x+box.width/2,box.y+box.height/2);await page.clock.runFor(200);
   const restored=await page.evaluate(([sel,id])=>{const s=displays[document.querySelector(sel).dataset.scene];return !s.peekId&&s.front===id;},[sel,before]);
   assert.ok(restored,scene+' front restored');
   // Leave entirely: still open at 250 ms, closed at 350 ms.
   await page.mouse.move(box.x+box.width/2,box.y-400);
   await page.clock.runFor(250);
   assert.ok(await page.locator(`${sel} .preview-panel`).isVisible(),scene+' grace 250 ms');
   await page.clock.runFor(100);
   assert.ok(await page.locator(`${sel} .preview-panel`).isHidden(),scene+' closed at 350 ms');
   // One click on Finder with its preview open: preview hidden and Documents in front.
   if(scene!=='taskbar'){
     // Zones rests with Documents in front, so there the click goes to Notes (the same one-click rule).
     const [clickApp,want]=scene==='zones'?['notes','notes']:['files','files'];
     const finder=page.locator(`${sel} .bar-app[data-app=${clickApp}]`);const fb=await finder.boundingBox();
     await page.mouse.move(fb.x+fb.width/2,fb.y+fb.height/2);await page.clock.runFor(120);
     assert.ok(await page.locator(`${sel} .preview-panel`).isVisible(),scene+' preview before the click');
     await page.mouse.down();await page.mouse.up();
     const after=await page.evaluate(sel=>{const s=displays[document.querySelector(sel).dataset.scene];return {hidden:s.previewPanel.hidden,front:s.front};},sel);
     assert.deepEqual(after,{hidden:true,front:want},scene+' click');
   }
   console.log(engine,scene,'→ 60 ms, 4 px, centrada, puente, peek y vuelta, gracia 250/350 ms'+(scene!=='taskbar'?', un clic oculta la vista y actúa':''));
  }
  // Red team #1: in the hero the preview closes 0.3 s after leaving the icon even along the bar, and on any bar click.
  await gotoHome(page,url);await page.clock.runFor(150);
  const safari=await page.locator('[data-scene=hero] .bar-app[data-app=browser]').boundingBox();
  const start=await page.locator('[data-scene=hero] .bar-start').boundingBox();
  const shown=()=>page.locator('[data-scene=hero] .preview-panel').isVisible();
  await page.mouse.move(safari.x+safari.width/2,safari.y+safari.height/2);await page.clock.runFor(120);assert.ok(await shown());
  await page.mouse.move(start.x+start.width/2,start.y+start.height/2,{steps:4});
  await page.clock.runFor(250);assert.ok(await shown(),'still open at 250 ms on the bar');
  await page.clock.runFor(110);assert.ok(!(await shown()),'closed 0.3 s after leaving the icon along the bar');
  await page.mouse.move(safari.x+safari.width/2,safari.y+safari.height/2);await page.clock.runFor(120);assert.ok(await shown());
  await page.evaluate(()=>displays.hero.nativeBar.querySelector('.bar-start').click());
  assert.ok(!(await shown()),'a bar click closes the preview');
  // Red team #2: the hero prompt steps aside while a preview or a panel is open, and comes back after.
  await page.mouse.move(0,0);
  await gotoHome(page,url);await page.clock.runFor(200);
  const prompt=()=>page.evaluate(()=>{const c=document.querySelector('[data-scene=hero] .cala-callout');return !c.hidden&&c.dataset.kind==='prompt';});
  assert.ok(await prompt(),'prompt at rest');
  await page.mouse.move(safari.x+safari.width/2,safari.y+safari.height/2);await page.clock.runFor(120);
  assert.ok(await shown());assert.ok(!(await prompt()),'prompt hidden under the preview');
  await page.mouse.move(safari.x+700,safari.y-480);await page.clock.runFor(450);
  assert.ok(await prompt(),'prompt back after the preview');
  await page.locator('[data-scene=hero] [data-face=wifi]').click();assert.ok(!(await prompt()),'prompt hidden under a panel');
  await page.locator('[data-scene=hero] [data-face=wifi]').click();assert.ok(await prompt(),'prompt back after the panel');
  console.log(engine,'hero → la vista se cierra 0,3 s después de salir del icono por la barra y con cualquier clic en la barra; la indicación se aparta con vista o panel y vuelve');
  assert.deepEqual(errors,[]);
 }finally{await browser.close();}
})().catch(e=>{console.error(e);process.exitCode=1});
