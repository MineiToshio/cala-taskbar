// brief-v12 §2: the phone hero with isMobile + hasTouch — frames, Menu sheet, touch outcomes, compact callouts, tour.
// Chromium drives real touch input through CDP (Input.dispatchTouchEvent). WebKit has no CDP, so taps use
// Playwright's touchscreen and holds and drags use touch PointerEvents dispatched on the hit element.
const assert=require('node:assert/strict');const {launch,watch,run,gotoHome}=require('./_v12lib.cjs');
const [url,engine]=process.argv.slice(2);
const frames=[[390,844,[201,281],[0,390,293,796],[796,844]],[375,667,[147,227],[0,375,239,619],[619,667]]];
const near=(a,b)=>Math.abs(a-b)<=1;
run(async()=>{const b=await launch(engine);try{
  // One mobile context for everything: single-process Chromium cannot open a second context.
  const ctx=await b.newContext({locale:'en-US',viewport:{width:390,height:844},isMobile:true,hasTouch:true});
  const p=await ctx.newPage();const errors=watch(p);
  const cdp=engine==='chromium'?await ctx.newCDPSession(p):null;
  for(const [w,h,cell,screen,bar] of frames)for(const lang of ['en','es']){
    await p.setViewportSize({width:w,height:h});await p.emulateMedia({reducedMotion:'reduce'});
    await gotoHome(p,new URL('/'+lang+'/',url).href);await p.evaluate(l=>{const s=document.querySelector('#language');s.value=l;s.dispatchEvent(new Event('change',{bubbles:true}));},lang);
    await p.waitForTimeout(100);
    const r=await p.evaluate(()=>{const R=s=>document.querySelector(s).getBoundingClientRect(),scr=displays.hero.region(),c=R('.hero-action-cell'),bb=R('[data-scene=hero] .native-bar');
      return {header:R('.site-header').bottom,cell:[c.top,c.bottom],screen:[scr.left,scr.right,scr.top,scr.bottom],bar:[bb.top,bb.bottom],sw:document.documentElement.scrollWidth,iw:innerWidth};});
    assert.ok(near(r.header,56),'header '+r.header);
    cell.forEach((v,i)=>assert.ok(near(r.cell[i],v),`${w} ${lang} cell ${r.cell}`));
    screen.forEach((v,i)=>assert.ok(near(r.screen[i],v),`${w} ${lang} screen ${r.screen}`));
    bar.forEach((v,i)=>assert.ok(near(r.bar[i],v),`${w} ${lang} bar ${r.bar}`));
    assert.equal(r.sw,r.iw,'horizontal overflow');
    // Every header link is reachable through the Menu sheet.
    const links=await p.evaluate(()=>[...document.querySelectorAll('.site-nav a')].map(a=>a.getAttribute('href')));
    await p.locator('#menu-button').tap();
    assert.equal(await p.locator('#menu-button').getAttribute('aria-expanded'),'true');
    const sheet=await p.evaluate(()=>[...document.querySelectorAll('#menu-sheet a')].filter(a=>a.getBoundingClientRect().height>0).map(a=>a.getAttribute('href')));
    assert.deepEqual(sheet,links);
    await p.locator('#menu-sheet a[href="#faq"]').tap();
    await p.waitForFunction(()=>Math.abs(document.querySelector('#faq').getBoundingClientRect().top)<120&&document.querySelector('#menu-sheet').hidden);
    assert.deepEqual(errors,[]);
    console.log(engine,w+'×'+h,lang,'marcos ±1, sin desbordamiento, menú con',sheet.length,'enlaces');
  }
  // Touch outcomes at 390 × 844.
  await p.setViewportSize({width:390,height:844});await p.emulateMedia({reducedMotion:'no-preference'});
  await gotoHome(p,url);await p.evaluate(()=>{const s=document.querySelector('#language');s.value='en';s.dispatchEvent(new Event('change',{bubbles:true}));});
  const center=async sel=>p.evaluate(s=>{const q=document.querySelector(s).getBoundingClientRect();return {x:q.x+q.width/2,y:q.y+q.height/2};},sel);
  const synth=(type,x,y)=>p.evaluate(([type,x,y])=>{const t=document.elementFromPoint(x,y);t.dispatchEvent(new PointerEvent(type,{bubbles:true,cancelable:true,composed:true,pointerId:7,pointerType:'touch',isPrimary:true,clientX:x,clientY:y,buttons:type==='pointerup'?0:1}));},[type,x,y]);
  const touchStart=(x,y)=>cdp?cdp.send('Input.dispatchTouchEvent',{type:'touchStart',touchPoints:[{x,y}]}):synth('pointerdown',x,y);
  const touchMove=(x,y)=>cdp?cdp.send('Input.dispatchTouchEvent',{type:'touchMove',touchPoints:[{x,y}]}):synth('pointermove',x,y);
  const touchEnd=(x,y)=>cdp?cdp.send('Input.dispatchTouchEvent',{type:'touchEnd',touchPoints:[]}):synth('pointerup',x,y);
  const topWindow=()=>p.evaluate(()=>{const s=displays.hero;const n=s.windowNodes.get(s.front);const q=n.getBoundingClientRect();const e=document.elementFromPoint(q.x+q.width/2,q.y+q.height/2);return n.contains(e)?s.windows.find(x=>x.id===s.front).app:null;});
  // Fix round #11: a touch screen reads "Tap one to try it".
  assert.match(await p.locator('#widgets-intro').textContent(),/Tap one to try it/);
  // Tap Finder → Documents is top-most.
  let c=await center('[data-scene=hero] .bar-app[data-app=files]');
  await p.touchscreen.tap(c.x,c.y);await p.waitForTimeout(400);
  assert.equal(await topWindow(),'files');
  // Long-press Safari 450 ms → preview.
  c=await center('[data-scene=hero] .bar-app[data-app=browser]');
  await touchStart(c.x,c.y);await p.waitForTimeout(520);
  assert.ok(await p.evaluate(()=>!displays.hero.previewPanel.hidden),'preview after 450 ms hold');
  await touchEnd(c.x,c.y);await p.waitForTimeout(200);
  assert.ok(await p.evaluate(()=>!displays.hero.previewPanel.hidden),'preview stays after release');
  // Tap card 2 → its window is front.
  const card2=await p.evaluate(()=>{const cards=displays.hero.previewPanel.querySelectorAll('.peek-card');const q=cards[1].getBoundingClientRect();return {x:q.x+q.width/2,y:q.y+q.height/2,id:cards[1].dataset.peek};});
  await p.touchscreen.tap(card2.x,card2.y);await p.waitForTimeout(400);
  assert.equal(await p.evaluate(()=>displays.hero.front),card2.id);
  // Tap the clock → Calendar, ≤ 374 wide and inside the stage.
  c=await center('[data-scene=hero] [data-face=calendar]');
  await p.touchscreen.tap(c.x,c.y);await p.waitForTimeout(400);
  const cal=await p.evaluate(()=>{const s=displays.hero,f=s.flyout.getBoundingClientRect(),st=s.root.getBoundingClientRect();return {id:s.panelId,visible:!s.flyout.hidden,w:f.width,inside:f.left>=st.left-.5&&f.right<=st.right+.5&&f.top>=st.top-.5&&f.bottom<=st.bottom+.5};});
  assert.deepEqual([cal.id,cal.visible,cal.inside],['calendar',true,true]);assert.ok(cal.w<=390-16,'calendar width '+cal.w);
  await p.evaluate(()=>displays.hero.closePanel());
  // Drag a title 80 px → the window moves 80 ± 1.
  // The phone windows span most of the width, so the 80 px drag goes down, where the screen has room.
  const t=await p.evaluate(()=>{const s=displays.hero,n=s.windowNodes.get(s.front),q=n.querySelector('.sample-title').getBoundingClientRect(),r=n.getBoundingClientRect();return {x:q.x+q.width*.6,y:q.y+q.height/2,top:r.top,id:s.front,room:s.region().bottom-r.bottom};});
  assert.ok(t.room>=80,'room below the window '+t.room);
  await touchStart(t.x,t.y);for(let i=1;i<=8;i++){await touchMove(t.x,t.y+i*10);await p.waitForTimeout(16);}await touchEnd(t.x,t.y+80);await p.waitForTimeout(100);
  const moved=await p.evaluate(id=>displays.hero.windowNodes.get(id).getBoundingClientRect().top,t.id);
  assert.ok(Math.abs(moved-t.top-80)<=1,'title drag moved '+(moved-t.top));
  // Vertical swipe on a window body scrolls the page (Chromium: real touch scroll; WebKit: the body allows vertical panning).
  const body=await p.evaluate(()=>{const s=displays.hero,n=s.windowNodes.get(s.front),q=n.getBoundingClientRect();const e=document.elementFromPoint(q.x+q.width/2,q.y+q.height*.7);return {x:q.x+q.width/2,y:q.y+q.height*.7,touch:getComputedStyle(e).touchAction};});
  assert.ok(!/none|pan-x/.test(body.touch)||/pan-y|manipulation|auto/.test(body.touch),'window body touch-action '+body.touch);
  if(cdp){const before=await p.evaluate(()=>scrollY);
    await cdp.send('Input.synthesizeScrollGesture',{x:Math.round(body.x),y:Math.round(body.y),yDistance:-240,gestureSourceType:'touch',speed:1200});
    await p.waitForTimeout(300);assert.ok(await p.evaluate(()=>scrollY)>before+50,'swipe scrolled');await p.evaluate(()=>scrollTo(0,0));}
  // Compact callouts: ≤ 48 tall, never over the bar.
  await p.evaluate(()=>{const s=displays.hero;s.explain({title:t('v12.autoHideTitle'),body:t('v12.autoHideBody'),anchor:s.nativeBar.querySelector('[data-app=files]')});});
  const co=await p.evaluate(()=>{const s=displays.hero,n=s.callout.node.getBoundingClientRect(),bb=s.nativeBar.getBoundingClientRect();return {h:n.height,overlap:n.bottom>bb.top+.5&&n.top<bb.bottom,compact:s.callout.node.hasAttribute('data-compact')};});
  assert.ok(co.h<=48,'compact callout '+co.h);assert.equal(co.overlap,false);
  assert.deepEqual(errors,[]);
  console.log(engine,'390×844 toque Finder → Documentos, mantener Safari → vista previa, tarjeta 2 al frente, reloj → Calendario',Math.round(cal.w),'px, título +80 px, desplazamiento vertical, aviso',Math.round(co.h),'px');
  // Advance through the tour; keycaps are visible during step 2.
  const completedRoutes = [];
  for (const requestedRoute of ['/en/','/es/']) {
    const route = new URL(requestedRoute,url);
    await gotoHome(p,route.href);
    await p.evaluate(()=>{document.querySelector('[data-scene=hero]').scrollIntoView({block:'start'});scrollTo(0,0);});await p.locator('#tour-start').tap();
    const next=p.locator('#tour-buttons:not([data-playing]) #tour-next');
    await next.tap();
    let keycaps=false;
    for(let i=0;i<80&&!keycaps;i++){await p.waitForTimeout(250);keycaps=await p.evaluate(()=>{const k=document.querySelector('.hero-stage > .key-hud');if(!k||k.hidden)return false;const q=k.getBoundingClientRect(),s=displays.hero.region(),key=k.querySelector('.cala-key:not([hidden])').getBoundingClientRect();return key.height>=48&&q.top>=s.top&&q.bottom<=s.bottom&&q.left>=0&&q.right<=innerWidth;});}
    assert.ok(keycaps,'keycaps visible in the stage during step 2');
    await next.tap();await next.tap();
    await next.waitFor();
    const final=await p.evaluate(()=>({
      count:document.querySelector('#tour-count').textContent,
      button:document.querySelector('#tour-next').textContent,
      panel:displays.hero.flyout.hidden?'':displays.hero.panelId,
      lang:document.documentElement.lang,
    }));
    assert.deepEqual(final,requestedRoute==='/es/'
      ? {count:'Paso 4 de 4',button:'Terminar',panel:'system',lang:'es'}
      : {count:'Step 4 of 4',button:'Finish',panel:'system',lang:'en'});
    completedRoutes.push(new URL(p.url()).pathname);
    console.log(engine,requestedRoute,final.count,final.button,final.panel);
  }
  assert.deepEqual(completedRoutes,['/en/','/es/'],'touch tour completed in both languages');
  assert.deepEqual(errors,[]);
  console.log(engine,'390×844 recorrido hasta la tarjeta final; teclas dentro del escenario en el paso 2');
}finally{await b.close();}});
