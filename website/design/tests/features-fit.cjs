// Fix round: at 1280×800 every chapter (copy, controls and stage) fits one screen, and Show demo
// brings a partly hidden stage fully into view before it plays.
const assert=require('node:assert/strict');
const {chromium,webkit}=require(process.env.CALA_PLAYWRIGHT_MODULE);
const [url,engine]=process.argv.slice(2);
const press=locator=>process.env.CALA_DOM_INPUT?locator.evaluate(el=>el.click()):locator.click();
(async()=>{
 const b=engine==='webkit'?await webkit.launch({executablePath:process.env.CALA_WEBKIT}):await chromium.launch({args:JSON.parse(process.env.CALA_CHROMIUM_ARGS)});
 try{
  const p=await b.newPage({locale:'en-US',viewport:{width:1280,height:800}});
  const errors=[];p.on('pageerror',e=>errors.push(e.message));
  for(const lang of ['en','es']){
   await p.goto(url);await p.locator('#language').selectOption(lang);
   const sizes=await p.evaluate(()=>[...document.querySelectorAll('.v9-chapter')].map(a=>Math.round(a.getBoundingClientRect().height)));
   assert.ok(sizes.every(h=>h<=760),lang+' '+sizes);
   console.log(engine,lang,'alturas de capítulo',sizes.join('/'));
  }
  for(const id of ['taskbar','switcher','zones','tray']){
   await p.evaluate(id=>{const a=document.querySelector('#feature-'+id);scrollTo({top:a.getBoundingClientRect().top+scrollY-(innerHeight-a.querySelector('.chapter-copy').offsetHeight-60),behavior:'instant'});},id);
   const before=await p.evaluate(id=>document.querySelector('[data-scene='+id+']').getBoundingClientRect().bottom>innerHeight,id);
   await press(p.locator('[data-demo='+id+']'));
   await p.waitForTimeout(900);
   const stage=await p.evaluate(id=>{const r=document.querySelector('[data-scene='+id+']').getBoundingClientRect(),t=document.querySelector('#feature-'+id+' .chapter-tools').getBoundingClientRect();return {stage:r.top>=0&&r.bottom<=innerHeight,tools:t.top>=0&&t.bottom<=innerHeight};},id);
   assert.ok(before,'stage started partly hidden');
   assert.deepEqual(stage,{stage:true,tools:true},id);
   await press(p.locator('[data-demo='+id+']'));
   await p.waitForFunction(id=>!chapterRuns.has(id),id);
  }
  assert.deepEqual(errors,[]);
  console.log(engine+' → capítulos ≤ 760 px a 1280 × 800, controles y escenario visibles a la vez tras «Show demo»');
 }finally{await b.close()}
})().catch(e=>{console.error(e);process.exitCode=1});
