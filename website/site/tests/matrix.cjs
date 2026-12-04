const {gotoHome}=require('./_v12lib.cjs');
const assert=require('node:assert/strict'),path=require('node:path'),fs=require('node:fs');
const {chromium,webkit}=require(process.env.CALA_PLAYWRIGHT_MODULE);
const [url,engine,shots]=process.argv.slice(2);
(async()=>{
 const browser=engine==='webkit'?await webkit.launch({executablePath:process.env.CALA_WEBKIT}):await chromium.launch({args:JSON.parse(process.env.CALA_CHROMIUM_ARGS)});
 try {
  const page=await browser.newPage({locale:"en-US",reducedMotion:'reduce'});
  const errors=[];page.on('pageerror',e=>errors.push(e.message));page.on('console',m=>{if(m.type()==='error')errors.push(m.text())});
  await page.clock.install({time:new Date('2026-11-30T16:00:00Z')});
  for(const [width,height] of [[1440,900],[412,915],[390,844],[375,667]])for(const colorScheme of ['light','dark'])for(const locale of ['en','es']){
    await page.setViewportSize({width,height});await page.emulateMedia({colorScheme});
    await gotoHome(page,new URL('/'+locale+'/?matrix=1',url).href);
    await page.locator('#language').selectOption(locale);
    await page.evaluate(()=>{for(const id of ['hero','taskbar','switcher','zones','widgets','placement','themes'])void displays[id];});
    const metrics=await page.evaluate(()=>{
      const ids=[...document.querySelectorAll('[data-widget]')].map(el=>el.dataset.widget);
      for(const id of ids){
        selectWidget(id);
        const panel=displays.widgets.flyout.getBoundingClientRect();
        if(!displays.widgets.flyout.hidden && (panel.left < -1 || panel.right>innerWidth+1))throw new Error(id+' overflow '+panel.right);
      }
      selectWidget('weather');
      const weather=displays.widgets.flyout;
      if(weather.scrollWidth>weather.clientWidth+1)throw new Error('Weather panel has horizontal overflow');
      weather.scrollTop=weather.scrollHeight;
      if(weather.lastElementChild.getBoundingClientRect().bottom>weather.getBoundingClientRect().bottom+1)
        throw new Error('Weather settings are clipped at the bottom of the panel');
      return {overflow:document.documentElement.scrollWidth-innerWidth,rows:ids.length,locale:document.documentElement.lang};
    });
    assert.deepEqual(metrics,{overflow:0,rows:19,locale});
    assert.deepEqual(errors,[]);
    console.log(engine+' '+width+'×'+height+' '+locale+' '+colorScheme+' → 19 widgets, 0 errores, 0 desbordamientos');
  }
  for(const [width,height] of [[320,640],[768,1024],[1024,768]]){
    await page.setViewportSize({width,height});await gotoHome(page,url+'?stress=1');
    await page.locator('#language').selectOption('es');await page.evaluate(()=>{
      document.documentElement.style.fontSize='200%';
      selectWidget('system');
    });
    assert.equal(await page.evaluate(()=>document.documentElement.scrollWidth),width);
  }
  assert.deepEqual(errors,[]);
  console.log(engine+' → ES 320/768/1024 px, raíz 200 %, sin desbordar');
 } finally {await browser.close();}
})().catch(e=>{console.error(e);process.exitCode=1});
