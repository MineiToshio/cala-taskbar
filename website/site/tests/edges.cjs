const {gotoHome}=require('./_v12lib.cjs');
const assert=require('node:assert/strict');
const {chromium,webkit}=require(process.env.CALA_PLAYWRIGHT_MODULE);
const [url,engine]=process.argv.slice(2);
(async()=>{
 const browser=engine==='webkit'?await webkit.launch({executablePath:process.env.CALA_WEBKIT}):await chromium.launch({args:JSON.parse(process.env.CALA_CHROMIUM_ARGS)});
 try{
  const page=await browser.newPage({locale:"en-US",viewport:{width:1440,height:900},reducedMotion:'reduce'});
  const errors=[];page.on('pageerror',e=>errors.push(e.message));
  await page.clock.install({time:new Date('2026-11-30T16:00:00Z')});
  const hero=page.locator('[data-scene=hero]');
  const bar=id=>hero.locator('.bar-app[data-app='+id+']');
  const window=id=>hero.locator('.desktop-windows [data-window='+id+']');
  const hit=async node=>assert.ok(await node.evaluate(el=>{const r=el.getBoundingClientRect();return el.contains(document.elementFromPoint(r.x+r.width/2,r.y+r.height/2))}));
  await gotoHome(page,url);
  await page.route('https://github.com/MineiToshio/cala-taskbar/releases/latest/download/Cala.dmg',route=>route.fulfill({body:'Fixture'}));
  const download=page.locator('#hero-rest .button-primary');await hit(download);
  await Promise.all([page.waitForURL('https://github.com/MineiToshio/cala-taskbar/releases/latest/download/Cala.dmg'),download.click()]);
  await page.goBack();
  const finder=bar('files');await finder.click();
  const red=window('files').locator('[data-window-action=close]');
  const box=await red.boundingBox();
  await page.mouse.move(box.x+box.width/2,box.y+box.height/2);await page.mouse.down();
  await page.mouse.move(box.x+box.width+30,box.y+box.height/2);
  await page.mouse.up();
  assert.ok(await window('files').isVisible());assert.equal(await page.evaluate(()=>displays.hero.drag),null);
  const title=window('files').locator('.sample-title');
  const before=await title.boundingBox();
  await page.mouse.move(before.x+before.width*.55,before.y+before.height/2);await page.mouse.down();
  await page.mouse.move(before.x+before.width*.55+60,before.y+before.height/2+35,{steps:6});
  const after=await title.boundingBox();
  await title.evaluate(node=>node.dispatchEvent(new PointerEvent('pointercancel',{bubbles:true,pointerId:displays.hero.drag.id})));
  await page.mouse.move(1439,1);await page.mouse.up();
  assert.deepEqual(await title.boundingBox(),after);
  assert.equal(await page.evaluate(()=>displays.hero.drag),null);
  for(const id of ['system','calendar','wifi','volume','claude-codex','servers','projects','battery','more']){
    const trigger=hero.locator('.native-bar [data-face='+id+']');await hit(trigger);await trigger.click();
    assert.ok(await hero.locator('.flyout[data-panel='+id+']').isVisible());
  }
  await hero.locator('.bar-spacer').click({button:'right'});
  assert.ok(await hero.locator('.native-menu').isVisible());
  await page.locator('#language').selectOption('es');
  assert.ok(await hero.locator('.native-menu').isVisible());
  assert.match(await hero.locator('.native-menu').innerText(),/Tema/);
  await hero.locator('.native-menu button').first().press('Escape');
  assert.ok(await hero.locator('.native-menu').isHidden());
  await hero.focus();await page.keyboard.down('Alt');await page.keyboard.press('Tab');
  assert.ok(await hero.locator('.switcher').isVisible());
  await page.keyboard.up('Alt');assert.ok(await hero.locator('.switcher').isHidden());
  await page.evaluate(()=>{
    const s=displays.hero,library=s.windows.find(w=>w.id==='library'),studio=s.windows.find(w=>w.id==='studio'),files=s.windows.find(w=>w.id==='files');
    library.closed=false;s.bring(library);s.bring(files);s.bring(studio);
  });
  const above=()=>page.evaluate(()=>{const s=displays.hero;return [[...s.windows.filter(w=>w.app==='browser'&&!w.closed).sort((a,b)=>a.z-b.z).map(w=>w.id)],s.windows.find(w=>w.id==='files').z,s.windows.find(w=>w.id==='library').z]});
  const initial=await above();assert.ok(initial[1]>initial[2]);
  await bar('browser').click();
  const both=await above();assert.ok(both[1]<both[2]);assert.deepEqual(both[0],initial[0]);
  await page.setViewportSize({width:1024,height:768});
  await hero.locator('[data-face=calendar]').waitFor();
  assert.ok(await hero.locator('.join-pill').isVisible());
  assert.deepEqual(errors,[]);
  console.log(engine+' → CTA real, puntero sobre semáforo no arrastra, pointercancel, 9 caras, menú bilingüe, ⌥Tab enfocado, dos ventanas y Join al estrechar');
 }finally{await browser.close();}
})().catch(e=>{console.error(e);process.exitCode=1});
