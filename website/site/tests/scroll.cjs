const {gotoHome}=require('./_v12lib.cjs');
const assert=require('node:assert/strict'),path=require('node:path');
const {chromium,webkit}=require(process.env.CALA_PLAYWRIGHT_MODULE);
const [url,engine,shots]=process.argv.slice(2);
(async()=>{
const browser=engine==='webkit'?await webkit.launch({executablePath:process.env.CALA_WEBKIT}):await chromium.launch({args:JSON.parse(process.env.CALA_CHROMIUM_ARGS)});
try{
 const p=await browser.newPage({locale:"en-US",viewport:{width:1440,height:900}});
 const errors=[];p.on('pageerror',e=>errors.push(e.message));p.on('console',m=>{if(m.type()==='error')errors.push(m.text());});
 await gotoHome(p,url);
 const shot=async(w,name)=>{if(shots)await p.screenshot({path:path.join(shots,String(w),engine+'-'+name+'.png')});};
 const original=await p.evaluate(()=>scrollY);
 const realFrames=async node=>{
   await node.evaluate(el=>el.addEventListener('click',()=>{
     const start=performance.now();
     window.navFrames=[];
     const sample=now=>{navFrames.push(scrollY);if(now-start<850)requestAnimationFrame(sample);};
     requestAnimationFrame(sample);
   },{once:true,capture:true}));
   await node.click();
   await p.waitForTimeout(880);
   return p.evaluate(()=>navFrames);
 };
 await shot(1440,'FB7-before');
 const frames=await realFrames(p.locator('.site-nav a[href="#features"]'));
 assert.ok(new Set(frames).size>=5);
 const top=await p.locator('#features').evaluate(e=>e.getBoundingClientRect().top);
 assert.ok(Math.abs(top-16)<=2,top);
 await shot(1440,'FB7-destination');
 await p.goBack();
 await p.waitForFunction(y=>Math.abs(scrollY-y)<2,original);
 await p.goForward();
 await p.waitForFunction(()=>Math.abs(document.querySelector('#features').getBoundingClientRect().top-16)<2);

 await gotoHome(p,url+'?direct=1#feature-thumbnails');
 await p.waitForFunction(()=>location.hash==='#feature-taskbar');
 const alias=await p.evaluate(()=>scrollY);
 await p.waitForTimeout(1000);
 assert.equal(await p.evaluate(()=>scrollY),alias);
 assert.ok(Math.abs(await p.locator('#feature-taskbar').evaluate(e=>e.getBoundingClientRect().top)-16)<=2);
 await p.emulateMedia({reducedMotion:'reduce'});
 await p.setViewportSize({width:375,height:667});
 await gotoHome(p,url+'?direct=2#widgets?w=join');
 await p.waitForFunction(()=>location.hash==='#widgets?w=calendar');
 await p.waitForTimeout(200);
 // v12: a widget deep link opens that widget's sheet.
 assert.ok(await p.locator('#widget-sheet').evaluate(d=>d.open));
 assert.ok(await p.locator('#widget-display .flyout[data-panel=calendar]').isVisible());
 await p.keyboard.press('Escape');

 const stableClick=async(selector,center=true)=>{
   const node=p.locator(selector);
   await node.evaluate((e,center)=>{
     if(center)e.scrollIntoView({block:'center',behavior:'instant'});
     e.addEventListener('click',()=>{
       window.deviation=[];
       const begin=performance.now(),top=e.getBoundingClientRect().top;
       const observe=now=>{deviation.push(Math.abs(e.getBoundingClientRect().top-top));if(now-begin<500)requestAnimationFrame(observe);};
       requestAnimationFrame(observe);
     },{capture:true,once:true});
   },center);
   await node.click();
   await p.waitForTimeout(525);
   const maximum=await p.evaluate(()=>Math.max(...deviation));
   assert.ok(maximum<=2,selector+' moved '+maximum);
   return maximum;
 };
 // v12: opening a widget sheet from a tile keeps the page where it is.
 const d1=await stableClick('.widget-tile[data-widget=docker]');
 await p.keyboard.press('Escape');
 const d2=await stableClick('.widget-tile[data-widget=projects]');
 await p.keyboard.press('Escape');
 await shot(375,'FB7-mobile-stable');
 await p.setViewportSize({width:1440,height:900});
 await gotoHome(p,url);
 const d3=await stableClick('[data-scene=hero] [data-face=calendar]');
 await p.evaluate(()=>window.scrollTo({top:0,behavior:'instant'}));
 const d4=await stableClick('#tour-start',false);
 assert.deepEqual(errors,[]);
 console.log(engine+' → nav '+new Set(frames).size+' posiciones, destino a '+top+' px, alias única, historial, ?w=join y estabilidad '+[d1,d2,d3,d4].join('/')+' px');
}finally{await browser.close();}
})().catch(e=>{console.error(e);process.exitCode=1});
