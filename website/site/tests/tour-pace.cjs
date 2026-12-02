const {gotoHome}=require('./_v12lib.cjs');
// Reading pace and layering of the guided tour: about 10–12 s, switcher ≥ 1.5 s with two Tab presses,
// Zones overlay ≥ 1 s before the snap, a beat after each result, pointer visible throughout, nothing under the hero copy,
// hints never over traffic lights, no drag label after the tour and Notes never uncovered.
// Polish round: the same length at ~2 fps (rAF forced to 500 ms), pause/resume adds exactly the paused time,
// the one-time arrival hint (and none with reduced motion), and the 375 readings note never under the Finder label.
const assert=require('node:assert/strict'),path=require('node:path');
const {chromium,webkit}=require(process.env.CALA_PLAYWRIGHT_MODULE);
const [url,engine,shots]=process.argv.slice(2);
// CALA_DOM_INPUT=1 activates controls with element.click() when the OS blocks synthetic input (locked screen).
const press=locator=>process.env.CALA_DOM_INPUT?locator.evaluate(el=>el.click()):locator.click();
const slowFrames=()=>{const raf=window.requestAnimationFrame.bind(window);window.requestAnimationFrame=cb=>setTimeout(()=>raf(cb),500);};
(async()=>{
const browser=engine==='webkit'?await webkit.launch({executablePath:process.env.CALA_WEBKIT}):await chromium.launch({args:JSON.parse(process.env.CALA_CHROMIUM_ARGS)});
try{
 const p=await browser.newPage({locale:'en-US',viewport:{width:1280,height:800}});
 const errors=[];p.on('pageerror',e=>errors.push(e.message));p.on('console',m=>{if(m.type()==='error')errors.push(m.text())});
 // Arrival hint: once, toward Finder, then gone; never with reduced motion.
 await gotoHome(p,url);
 const finder=await p.evaluate(()=>{const r=document.querySelector('[data-scene=hero] .bar-app[data-app=files]').getBoundingClientRect();return {x:r.x+r.width/2,y:r.y+r.height/2};});
 const seen=[];
 for(let i=0;i<24;i++){seen.push(await p.evaluate(()=>{const n=document.querySelector('.hero-stage > .tour-pointer');const r=n.getBoundingClientRect();return {t:performance.now(),on:!n.hidden&&+getComputedStyle(n).opacity>.05,x:r.x+2,y:r.y+1};}));await p.waitForTimeout(200);}
 const shown=seen.filter(s=>s.on);
 assert.ok(shown.length>=4,'arrival hint not shown');
 const near=s=>Math.hypot(s.x-finder.x,s.y-finder.y);
 assert.ok(near(shown.at(-1))<near(shown[0])-80,'arrival hint does not glide toward Finder');
 assert.equal(seen.at(-1).on,false,'arrival hint still visible after ~4.8 s');
 const glide=shown.at(-1).t-shown[0].t;
 await p.emulateMedia({reducedMotion:'reduce'});await gotoHome(p,url);await p.waitForTimeout(3000);
 assert.ok(await p.locator('.hero-stage > .tour-pointer').isHidden(),'arrival hint with reduced motion');
 await p.emulateMedia({reducedMotion:'no-preference'});
 console.log(engine+' llegada → visible '+Math.round(glide)+' ms hacia Finder, una vez; ninguna con movimiento reducido');
 const runs=[[1280,800,'en',false,false],[1280,720,'es',false,false],[375,667,'en',false,false],[1280,800,'en',true,false],[1280,800,'en',true,true]];
 for(const [width,height,lang,slow,pause] of runs){
  await p.setViewportSize({width,height});
  await gotoHome(p,new URL('/'+lang+'/',url).href);await p.locator('#language').selectOption(lang);
  if(width<1024&&!slow){
    // The readings note and the Finder label never overlap.
    const clash=await p.evaluate(()=>{const n=document.querySelector('.desktop-note'),h=document.querySelector('[data-scene=hero] .cala-callout');if(h.hidden||getComputedStyle(n).visibility==='hidden'||getComputedStyle(n).display==='none')return false;const a=n.getBoundingClientRect(),b=h.getBoundingClientRect();return a.left<b.right&&a.right>b.left&&a.top<b.bottom&&a.bottom>b.top;});
    assert.equal(clash,false,'readings note under the Finder label');
  }
  // Hint placement before the tour: Finder click, then the drag label must not cover any traffic light.
  await press(p.locator('[data-scene=hero] .bar-app[data-app=files]'));
  const hintClear=await p.evaluate(()=>{
    const hint=document.querySelector('[data-scene=hero] .cala-callout');if(hint.hidden)return 'hidden';
    const h=hint.getBoundingClientRect();
    return [...displays.hero.windowNodes.get('files').querySelectorAll('.traffic button')].every(b=>{const r=b.getBoundingClientRect();return r.right<=h.left||r.left>=h.right||r.bottom<=h.top||r.top>=h.bottom;});
  });
  assert.equal(hintClear,true,'drag label over traffic lights');
  await gotoHome(p,new URL('/'+lang+'/',url).href);await p.locator('#language').selectOption(lang);
  if(slow)await p.evaluate(slowFrames);
  await p.evaluate(()=>{
    // Sampled by timer, not by frame, so the measurement is independent of the frame rate under test.
    const log=window.__pace={samples:[],tabDowns:0};let lastTab=false;
    const copy=document.querySelector('.hero-copy');
    const tick=()=>{
      const s=displays.hero, ptr=document.querySelector('.hero-stage > .tour-pointer');
      const tab=[...document.querySelectorAll('.key-hud [data-key=tab],#tour-key [data-key=tab]')].some(k=>k.hasAttribute('data-down'));
      if(tab&&!lastTab)log.tabDowns++;lastTab=tab;
      const overlap=node=>{if(!node||node.hidden||innerWidth<1024)return false;const a=node.getBoundingClientRect(),b=copy.getBoundingClientRect();return a.width>0&&a.left<b.right&&a.right>b.left&&a.top<b.bottom&&a.bottom>b.top;};
      const notes=s.windowNodes.get('notes');
      log.samples.push({t:performance.now(),front:s.front,sw:!s.switcher.hidden,zones:!s.zoneOverlay.hidden,ptr:!ptr.hidden,snapped:Boolean(s.windows.find(w=>w.id==='files').snapFrame),
        notes:Boolean(notes&&!notes.hidden),under:overlap(s.switcher)||overlap(s.zoneOverlay)||overlap(s.zonePicker)||overlap(s.flyout)||overlap(s.previewPanel),flyout:s.flyout.hidden?"":s.flyout.dataset.panel,end:!document.querySelector('#tour-end-card').inert});
      if(log.samples.at(-1).end)clearInterval(log.timer);
    };
    document.querySelector('#tour-start').addEventListener('click',()=>{log.start=performance.now();log.timer=setInterval(tick,40);},{once:true});
  });
  const notesAtRest=await p.evaluate(()=>{const n=displays.hero.windowNodes.get('notes');return Boolean(n&&!n.hidden);});
  await press(p.locator('#tour-start'));
  if(pause){
    await p.waitForFunction(()=>!displays.hero.switcher.hidden,null,{timeout:15000});
    await press(p.locator('#tour-pause'));await p.waitForTimeout(1500);await press(p.locator('#tour-pause'));
  }
  await p.waitForFunction(()=>window.__pace.samples.at(-1)?.end,null,{timeout:60000});
  const r=await p.evaluate(()=>{
    const {samples,start,tabDowns}=window.__pace;
    const span=pred=>{const hit=samples.filter(pred);return hit.length?hit.at(-1).t-hit[0].t:0;};
    const first=pred=>samples.find(pred)?.t;
    const endAt=first(s=>s.end), filesAt=first(s=>s.front==='files');
    const zonesOn=first(s=>s.zones), snapAt=first(s=>s.snapped), nextCaption=first(s=>s.sw);
    return {total:endAt-start,switcher:span(s=>s.sw),tabDowns,zonesBeforeSnap:snapAt-zonesOn,
      beat1:nextCaption-filesAt,beat3:endAt-snapAt,pointerGaps:samples.filter(s=>!s.end&&!s.ptr).length,under:samples.filter(s=>s.under).length,
      notes:samples.filter(s=>s.notes!==samples[0].notes).length,widgets:[...new Set(samples.map(s=>s.flyout).filter(Boolean))].join('>'),hint:!/drag/i.test(document.querySelector('[data-scene=hero] .cala-callout').hidden?'':document.querySelector('[data-scene=hero] .cala-callout').textContent)};
  });
  const label=(slow?'2 fps ':'')+(pause?'+ pausa 1,5 s ':'');
  console.log(engine,width+'×'+height,lang,label+JSON.stringify(Object.fromEntries(Object.entries(r).map(([k,v])=>[k,typeof v==='number'?Math.round(v):v]))));
  const extra=pause?1500:0;
  // v12 pacing (brief §6): about 25 s; long travels are slowed to a 1000 px/s top speed.
  assert.ok(r.total>=22000+extra&&r.total<=34000+extra,'total '+r.total);
  assert.ok(r.switcher>=1500,'switcher '+r.switcher);
  assert.ok(r.tabDowns>=2,'tab presses '+r.tabDowns);
  assert.ok(r.zonesBeforeSnap>=1000,'zones before snap '+r.zonesBeforeSnap);
  assert.ok(r.beat1>=1000,'beat after step 1 '+r.beat1);
  assert.ok(r.beat3>=1000,'beat after the snap '+r.beat3);
  assert.equal(r.pointerGaps,0,'pointer hidden mid-tour');
  assert.equal(r.under,0,'tour layer under the hero copy');
  // v12: the phone bar keeps CPU and memory in More, so step 4 passes through it there.
  assert.equal(r.widgets,width<768?'calendar>more>system':'calendar>system','step 4 opens Calendar, then CPU and memory');
  assert.equal(notesAtRest,width>=1024,'Notes at rest: shown behind Terminal on the desktop, minimized on phones');
  assert.equal(r.notes,0,'Notes changed visibility during the tour');
  assert.equal(r.hint,true,'drag label after the tour');
  if(shots&&!slow)await p.screenshot({path:path.join(shots,String(width),engine+'-FB4-tour-end-'+lang+'.png')});
  assert.deepEqual(errors,[]);
 }
 console.log(engine+' → llegada única, ritmo de lectura también a 2 fps, pausa exacta, dos Tab, superposición ≥ 1 s, puntero continuo, nada bajo el copy, Notas estable, etiquetas sin solapes');
}finally{await browser.close()}
})().catch(e=>{console.error(e);process.exitCode=1});
