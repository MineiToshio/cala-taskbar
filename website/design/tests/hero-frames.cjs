const assert=require('node:assert/strict');
const {chromium,webkit}=require(process.env.CALA_PLAYWRIGHT_MODULE);
const path=require('node:path'), fs=require('node:fs');
const [url,engine,shots]=process.argv.slice(2);
const sizes=[
 [1280,720,65,467,1256],[1366,768,65,496,1342],[1440,900,65,522,1416],[1920,1080,65,708,1736],
 [1024,768,65,423,1000],[390,844,310,0,390],[375,667,249,0,375]
];
(async()=>{
 const browser = engine==='webkit'?await webkit.launch({executablePath:process.env.CALA_WEBKIT}):await chromium.launch({args:JSON.parse(process.env.CALA_CHROMIUM_ARGS)});
 try{
 const page=await browser.newPage({locale:"en-US",reducedMotion:'reduce'});
 const errors=[];
 page.on('pageerror',err=>errors.push(err.message));
 page.on('console',m=>{if(m.type()==='error')errors.push(m.text())});
 for(const [w,h,y,x0,x1] of sizes)for(const locale of ['en','es']){
   await page.setViewportSize({width:w,height:h});
   await page.goto(url);
   await page.locator('#language').selectOption(locale);
   const result=await page.evaluate(()=>{
     const hero=displays.hero, box=s=>document.querySelector(s).getBoundingClientRect();
     const region=hero.region(),bar=box('[data-scene=hero] .native-bar');
     const hits=['.desktop-windows [data-window=files] .sample-title',...['close','minimize','maximize'].map(action=>'[data-scene=hero] [data-window=files] [data-window-action='+action+']'),
      '[data-scene=hero] .bar-app[data-app=files]','#hero-rest .button-primary','#tour-start'];
     return {
       frame:[box('.site-header').height,region.x,region.right,region.y,region.bottom,bar.x,bar.right,bar.top,bar.bottom],
       overflow:document.documentElement.scrollWidth-innerWidth,
       hits:hits.map(s=>{const node=document.querySelector(s);const r=node?.getBoundingClientRect();const hit=r&&document.elementFromPoint(r.x+r.width/2,r.y+r.height/2);return [s,Boolean(hit&&node.contains(hit)),hit?.outerHTML.slice(0,150)]}),
       headline:box('#hero-title').height/parseFloat(getComputedStyle(document.querySelector('#hero-title')).lineHeight),
       copy:document.querySelector('#hero-title').textContent.trim()
     };
   });
   const want=[w>=1024?65:56,x0,x1,y,h-48,0,w,h-48,h];
   assert.ok(result.frame.every((value,i)=>Math.abs(value-want[i])<=1),JSON.stringify({w,h,locale,want,result}));
   assert.equal(result.overflow,0);
   assert.ok(result.hits.every(([,hit])=>hit),JSON.stringify({w,h,locale,hits:result.hits}));
   assert.ok(result.headline<=2.02 && result.copy.length>0,JSON.stringify(result));
   if(shots&&locale==='en'){
      const dir=path.join(shots,String(w));fs.mkdirSync(dir,{recursive:true});
      await page.screenshot({path:path.join(dir,engine+'-FB1-hero.png')});
   }
   if(locale==='en')console.log(engine+' '+w+'×'+h+' → '+result.frame.map(v=>Math.round(v)).join(', '));
 }
 await page.setViewportSize({width:1440,height:900});
 await page.goto(url);
 const finder=page.locator('[data-scene=hero] .bar-app[data-app=files]');
 await finder.click();
 assert.equal(await page.evaluate(()=>displays.hero.front),'files');
 const node=page.locator('[data-scene=hero] [data-window=files]');
 const title=await node.locator('.sample-title').boundingBox();
 await page.mouse.move(title.x+title.width*.45,title.y+14);
 await page.mouse.down();
 await page.mouse.move(1438,350,{steps:8});
 await page.mouse.up();
 assert.equal(await page.evaluate(()=>Boolean(displays.hero.drag)),false);
 assert.equal(await node.evaluate(el=>el===displays.hero.windowNodes.get('files')),true);
 assert.ok(await node.evaluate(el=>el.getBoundingClientRect().right<=displays.hero.region().right+1));
 await page.locator('[data-scene=hero] [data-face=system]').click();
 assert.ok(await page.locator('[data-scene=hero] .flyout[data-panel=system]').isVisible());
 assert.deepEqual(errors,[]);
 console.log(engine+' → EN/ES, 7 medidas, click inicial, arrastre capturado, Sistema visible');
 }finally{await browser.close()}
})().catch(e=>{console.error(e);process.exitCode=1});
