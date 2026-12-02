const {gotoHome}=require('./_v12lib.cjs');
// brief-v11 §1.3: centred copy band, full-width screen below it, windows never above the screen top,
// CTAs always reachable, one-line H1 on the desktop, frames ±1 in EN and ES.
const assert=require('node:assert/strict'),path=require('node:path'),fs=require('node:fs');
const {chromium,webkit}=require(process.env.CALA_PLAYWRIGHT_MODULE);
const [url,engine,shots]=process.argv.slice(2);
const frames=[
 // viewport, header, band bottom, action cell [top,bottom], screen [left,right,top,bottom], bar [top,bottom]
 [1280,720,65,316,[228,316],[24,1256,332,672],[672,720]],
 [1440,900,65,340,[252,340],[24,1416,356,852],[852,900]],
 [1920,1080,65,375,[287,375],[24,1896,391,1032],[1032,1080]],
 [1024,768,65,null,null,[24,1000,null,720],[720,768]],
 // v12 phone frames (brief-v12 §2)
 [390,844,56,293,[201,281],[0,390,293,796],[796,844]],
 [375,667,56,239,[147,227],[0,375,239,619],[619,667]]
];
const near=(a,b)=>b===null||Math.abs(a-b)<=1;
(async()=>{
 const browser=engine==='webkit'?await webkit.launch({executablePath:process.env.CALA_WEBKIT}):await chromium.launch({args:JSON.parse(process.env.CALA_CHROMIUM_ARGS)});
 try{
  const page=await browser.newPage({locale:'en-US',reducedMotion:'reduce'});
  const errors=[];page.on('pageerror',e=>errors.push(e.message));page.on('console',m=>{if(m.type()==='error')errors.push(m.text())});
  for(const [w,h,header,band,cell,screen,bar] of frames)for(const lang of ['en','es'])for(const scheme of ['light','dark']){
   if(scheme==='dark'&&lang==='es')continue;
   await page.setViewportSize({width:w,height:h});await page.emulateMedia({colorScheme:scheme,reducedMotion:'reduce'});
   await gotoHome(page,new URL('/'+lang+'/',url).href);await page.locator('#language').selectOption(lang);
   // The screen follows the band through a ResizeObserver: wait for it to settle (one frame or two).
   await page.waitForFunction(()=>innerWidth<1024||Math.abs(displays.hero.region().top-document.querySelector('.hero-copy').getBoundingClientRect().bottom-16)<.6);
   await page.waitForTimeout(120);
   const r=await page.evaluate(()=>{
     const R=s=>document.querySelector(s).getBoundingClientRect(),hero=displays.hero,scr=hero.region(),c=R('.hero-action-cell'),b=R('[data-scene=hero] .native-bar');
     const h1=document.querySelector('#hero-title');
     const wins=[...hero.windowNodes.values()].filter(n=>!n.hidden).map(n=>n.getBoundingClientRect());
     const hit=s=>{const n=document.querySelector(s);const q=n.getBoundingClientRect();const e=document.elementFromPoint(q.x+q.width/2,q.y+q.height/2);return Boolean(e&&n.contains(e));};
     return {header:R('.site-header').height,band:innerWidth>=1024?R('.hero-copy').bottom:R('.hero-copy').bottom,cell:[c.top,c.bottom],screen:[scr.left,scr.right,scr.top,scr.bottom],bar:[b.top,b.bottom],
       lines:Math.round(h1.getBoundingClientRect().height/parseFloat(getComputedStyle(h1).lineHeight)),overflow:document.documentElement.scrollWidth-innerWidth,
       spread:(Math.max(...wins.map(q=>q.right))-Math.min(...wins.map(q=>q.left)))/scr.width,above:wins.filter(q=>q.top<scr.top-.5).length,
       nearBar:wins.filter(q=>q.bottom>b.top-16).length,
       hits:['.desktop-windows [data-window=files] .sample-title',...['close','minimize','maximize'].map(a=>'[data-scene=hero] [data-window=files] [data-window-action='+a+']'),'[data-scene=hero] .bar-app[data-app=files]','#hero-rest .button-primary','#tour-start'].map(hit)};
   });
   const tag=JSON.stringify({w,h,lang,scheme,r});
   assert.ok(near(r.header,header),tag);
   assert.ok(near(r.band,band),tag);
   if(cell){assert.ok(near(r.cell[0],cell[0])&&near(r.cell[1],cell[1]),tag);}
   assert.ok(r.screen.every((v,i)=>near(v,screen[i])),tag);
   assert.ok(near(r.bar[0],bar[0])&&near(r.bar[1],bar[1]),tag);
   assert.equal(r.lines,w>=1024?1:2,tag);
   assert.equal(r.overflow,0,tag);
   assert.ok(r.spread>=.85,tag);
   assert.equal(r.above,0,tag);
   assert.equal(r.nearBar,0,'window within 16 px of the bar '+tag);
   assert.ok(r.hits.every(Boolean),tag);
   if(lang==='en'&&scheme==='light')console.log(engine,w+'×'+h,'banda',Math.round(r.band),'celda',r.cell.map(Math.round).join('–'),'pantalla',r.screen.map(Math.round).join('/'),'barra',r.bar.map(Math.round).join('–'),'extensión',r.spread.toFixed(2));
   if(shots){const dir=path.join(shots);fs.mkdirSync(dir,{recursive:true});if(scheme==='light')await page.screenshot({path:path.join(dir,`hero-${w}-${lang}.png`)});}
  }
  // After dragging every window up 600 px, Zoom and each Zones snap: no window above the screen top, CTAs still hit.
  for(const [w,h] of [[1280,720],[1440,900],[1920,1080]]){
   await page.setViewportSize({width:w,height:h});await gotoHome(page,url);
   const check=async label=>{
     const r=await page.evaluate(()=>{const hero=displays.hero,scr=hero.region();const wins=[...hero.windowNodes.values()].filter(n=>!n.hidden).map(n=>n.getBoundingClientRect());
       const hit=s=>{const n=document.querySelector(s);const q=n.getBoundingClientRect();const e=document.elementFromPoint(q.x+q.width/2,q.y+q.height/2);return Boolean(e&&n.contains(e));};
       return {above:wins.filter(q=>q.top<scr.top-.5).length,cta:[hit('#hero-rest .button-primary'),hit('#tour-start')]};});
     assert.deepEqual(r,{above:0,cta:[true,true]},w+' '+label);
   };
   for(const id of ['files','studio','terminal','notes']){
     const title=page.locator(`[data-scene=hero] [data-window=${id}] .sample-title`);
     await page.evaluate(id=>displays.hero.bring(displays.hero.windows.find(x=>x.id===id)),id);
     const b=await title.boundingBox();
     await page.mouse.move(b.x+b.width*.5,b.y+b.height/2);await page.mouse.down();await page.mouse.move(b.x+b.width*.5,b.y-600,{steps:6});await page.mouse.up();
     await check('drag '+id);
   }
   await page.locator('[data-scene=hero] [data-window=files] [data-window-action=maximize]').click();await check('zoom');
   await page.locator('[data-scene=hero] [data-window=files] [data-window-action=maximize]').click();
   for(let index=0;index<8;index++){
     const zones=await page.evaluate(i=>{const s=displays.hero;s.showZones(i,null);return s.zoneRects().length;},index);
     for(let z=0;z<zones;z++){await page.evaluate(([i,z])=>{const s=displays.hero;s.showZones(i,z);s.snap(s.windows.find(x=>x.id==='files'));},[index,z]);await check('zone '+index+'.'+z);}
   }
  }
  assert.deepEqual(errors,[]);
  console.log(engine+' → banda centrada, pantalla a todo el ancho, H1 en una línea, ninguna ventana sobre la pantalla tras arrastres, zoom y 8 distribuciones de Zonas, CTA siempre accesibles');
 }finally{await browser.close();}
})().catch(e=>{console.error(e);process.exitCode=1});
