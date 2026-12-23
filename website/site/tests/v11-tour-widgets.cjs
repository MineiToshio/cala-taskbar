const {gotoHome}=require('./_v12lib.cjs');
// brief-v11 §3: tour step 4 opens Calendar, then CPU and memory; each press tip hit-tests its face; System stays open
// until Finish without touching the action cell (four frames); the CPU-in-More fallback; the third arrival prompt.
const assert=require('node:assert/strict');
const {chromium,webkit}=require(process.env.CALA_PLAYWRIGHT_MODULE);
const [url,engine]=process.argv.slice(2);
const copy=require('../src/i18n/'+new URL(url).pathname.split('/')[1]+'.json');
const press=locator=>process.env.CALA_DOM_INPUT?locator.evaluate(el=>el.click()):locator.click();
const instrument=()=>{
  window.__presses=[];window.__panels=[];
  const original=Tour.prototype.press;
  Tour.prototype.press=async function(node,action){
    const target=typeof node==='function'?node():node, hit=document.elementFromPoint(this.x,this.y);
    window.__presses.push({step:this.step,face:target?.dataset?.face||target?.dataset?.app||'title',ok:Boolean(target&&hit&&target.contains(hit))});
    return original.call(this,node,action);
  };
  const timer=setInterval(()=>{const f=displays.hero.flyout;const id=f.hidden?'':f.dataset.panel;if(id&&window.__panels.at(-1)!==id)window.__panels.push(id);},40);
  window.__stopPanels=()=>clearInterval(timer);
};
(async()=>{
 const browser=engine==='webkit'?await webkit.launch({executablePath:process.env.CALA_WEBKIT}):await chromium.launch({args:JSON.parse(process.env.CALA_CHROMIUM_ARGS)});
 try{
  const p=await browser.newPage({locale:'en-US',viewport:{width:1440,height:900}});
  const errors=[];p.on('pageerror',e=>errors.push(e.message));p.on('console',m=>{if(m.type()==='error')errors.push(m.text())});
  const next=p.locator('#tour-buttons:not([data-playing]) #tour-next');
  // The guide card slides in for 200 ms. A click during the slide makes Playwright retry with forced scrolls, which
  // the phone's smooth scrolling carries on after the click, taking the demo off screen. Click once the card rests.
  const pressNext=async()=>{
    await next.waitFor();
    await p.waitForFunction(()=>document.querySelector('#tour-buttons').getAnimations().every(a=>a.playState==='finished'));
    await press(next);
  };
  const runTour=async()=>{
    await p.evaluate(instrument);
    await press(p.locator('#tour-start'));
    for(let step=1;step<4;step++)await pressNext();
    await next.waitFor();
    await p.waitForFunction(()=>window.__panels.at(-1)==='system');
    return p.evaluate(()=>{window.__stopPanels();const f=displays.hero.flyout.getBoundingClientRect(),c=document.querySelector('.hero-action-cell').getBoundingClientRect();
      return {presses:window.__presses.filter(x=>x.step===3),panels:window.__panels.join('>'),open:displays.hero.flyout.hidden?'':displays.hero.flyout.dataset.panel,
        clear:!(f.left<c.right&&f.right>c.left&&f.top<c.bottom&&f.bottom>c.top)};});
  };
  for(const [w,h] of [[1280,720],[1440,900],[1920,1080],[390,844]]){
    await p.setViewportSize({width:w,height:h});await gotoHome(p,url);
    const r=await runTour();
    // v12: the phone bar keeps CPU in More (brief-v12 §2), so step 4 goes through More there.
    assert.deepEqual(r.presses.map(x=>[x.face,x.ok]),w<768?[['calendar',true],['more',true],['system',true]]:[['calendar',true],['system',true]],w+' '+JSON.stringify(r));
    assert.equal(r.panels,w<768?'calendar>more>system':'calendar>system',w+' '+r.panels);
    assert.equal(r.open,'system');assert.ok(r.clear,w+' System over the action cell');
    // Finish closes System and uncovers the snapped Documents window.
    await pressNext();
    const after=await p.evaluate(()=>{
      const s=displays.hero,n=s.windowNodes.get('files'),q=n.getBoundingClientRect(),hit=document.elementFromPoint(q.x+q.width/2,q.y+q.height/2);
      const start=document.querySelector('#tour-start'),r=start.getBoundingClientRect();
      return {closed:s.flyout.hidden,files:n.contains(hit),start:document.activeElement===start && r.top>=0 && r.bottom<=innerHeight};
    });
    assert.deepEqual(after,{closed:true,files:true,start:true},w+' after Finish');
    console.log(engine,w+'×'+h,'paso 4 →',r.panels,'· cada pulsación sobre su control · System visible hasta Terminar');
  }
  // CPU and memory moved to More: the guide opens More first, then CPU inside it.
  await p.setViewportSize({width:1440,height:900});await gotoHome(p,url);
  await p.evaluate(()=>{placeWidget(trayPlacement,'system','more');publishPlacement();});
  const more=await runTour();
  await p.evaluate(()=>{placeWidget(trayPlacement,'system','bar',3);publishPlacement();});
  assert.deepEqual(more.presses.map(x=>[x.face,x.ok]),[['calendar',true],['more',true],['system',true]],JSON.stringify(more));
  assert.equal(more.open,'system');
  console.log(engine,'CPU en Más → Calendario, Más, CPU y memoria');
  // Arrival chain: Finder → drag → clock. The clock prompt points at the clock; a click hides it and opens Calendar.
  await gotoHome(p,url);
  await p.locator('[data-scene=hero] .bar-app[data-app=files]').click();await p.mouse.move(5,5);await p.waitForTimeout(400);
  const title=await p.locator('[data-scene=hero] [data-window=files] .sample-title').boundingBox();
  await p.mouse.move(title.x+title.width*.6,title.y+14);await p.mouse.down();await p.mouse.move(title.x+title.width*.6+140,title.y+80,{steps:6});await p.mouse.up();
  await p.waitForTimeout(300);
  const prompt=await p.evaluate(()=>{const c=document.querySelector('[data-scene=hero] .cala-callout'),clock=displays.hero.nativeBar.querySelector('[data-face=calendar]').getBoundingClientRect(),tail=c.querySelector('.callout-tail').getBoundingClientRect();
    return {visible:!c.hidden,text:c.textContent,offset:Math.abs(tail.left+tail.width/2-(clock.left+clock.width/2))};});
  assert.ok(prompt.visible&&prompt.text.includes(copy['v11.clockPrompt']),JSON.stringify(prompt));
  assert.ok(prompt.offset<=2,'clock prompt offset '+prompt.offset);
  await p.locator('[data-scene=hero] [data-face=calendar]').click();
  assert.ok(await p.locator('[data-scene=hero] .flyout[data-panel=calendar]').isVisible());
  assert.ok(await p.locator('[data-scene=hero] .cala-callout').isHidden());
  assert.deepEqual(errors,[]);
  console.log(engine+' → indicación del reloj apuntando al reloj ('+prompt.offset.toFixed(1)+' px); el clic la oculta y abre Calendario');
 }finally{await browser.close();}
})().catch(e=>{console.error(e);process.exitCode=1});
