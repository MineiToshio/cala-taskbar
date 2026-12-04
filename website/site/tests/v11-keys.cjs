const {gotoHome}=require('./_v12lib.cjs');
// brief-v11 §5: during tour step 2 the keycap HUD is visible, keys ≥ 48 × 48 with labels, ink/face ≥ 7:1,
// centred on the screen, 20 px above the bar, never over the switcher; a real ⌥Tab shows ⌥ pressed.
const assert=require('node:assert/strict');
const {chromium,webkit}=require(process.env.CALA_PLAYWRIGHT_MODULE);
const [url,engine]=process.argv.slice(2);
const press=locator=>process.env.CALA_DOM_INPUT?locator.evaluate(el=>el.click()):locator.click();
(async()=>{
 const browser=engine==='webkit'?await webkit.launch({executablePath:process.env.CALA_WEBKIT}):await chromium.launch({args:JSON.parse(process.env.CALA_CHROMIUM_ARGS)});
 try{
  const p=await browser.newPage({locale:'en-US'});
  const errors=[];p.on('pageerror',e=>errors.push(e.message));p.on('console',m=>{if(m.type()==='error')errors.push(m.text())});
  const measure=()=>p.evaluate(()=>{
    const hud=document.querySelector('.key-hud'),scr=displays.hero.region(),bar=displays.hero.nativeBar.getBoundingClientRect(),r=hud.getBoundingClientRect(),sw=displays.hero.switcher;
    const keys=[...hud.querySelectorAll('.cala-key:not([hidden])')].map(k=>{const b=k.querySelector('kbd').getBoundingClientRect();return {w:b.width,h:b.height,label:k.querySelector('small').textContent.trim()};});
    const parse=v=>{const m=v.match(/[\d.]+/g).map(Number);return v.startsWith('color(')?m.slice(0,3).map(x=>x*255):m.slice(0,3);};
    const lum=([r,g,b])=>{const f=v=>{v/=255;return v<=.04045?v/12.92:((v+.055)/1.055)**2.4};return .2126*f(r)+.7152*f(g)+.0722*f(b)};
    const kbd=hud.querySelector('.cala-key[data-key=tab] kbd'),cs=getComputedStyle(kbd),a=lum(parse(cs.color)),b=lum(parse(cs.backgroundColor));
    const s=sw.getBoundingClientRect();
    return {visible:!hud.hidden,keys,contrast:(Math.max(a,b)+.05)/(Math.min(a,b)+.05),centre:Math.abs(r.left+r.width/2-(scr.left+scr.width/2)),bottom:bar.top-20-r.bottom,
      switcher:!sw.hidden,overlap:!sw.hidden&&s.left<r.right&&s.right>r.left&&s.top<r.bottom&&s.bottom>r.top};
  });
  for(const [w,h] of [[1280,720],[1440,900],[1920,1080],[390,844]]){
    await p.setViewportSize({width:w,height:h});await gotoHome(p,url);
    await press(p.locator('#tour-start'));
    await press(p.locator('#tour-buttons:not([data-playing]) #tour-next'));
    await p.waitForFunction(()=>!displays.hero.switcher.hidden,null,{timeout:15000});
    const samples=[];
    while(await p.evaluate(()=>!displays.hero.switcher.hidden)){samples.push(await measure());await p.waitForTimeout(150);}
    const r=samples[0];
    assert.ok(samples.length>=5,'switcher samples '+samples.length);
    assert.ok(r.visible,'hud visible');
    assert.ok(r.keys.length===2&&r.keys.every(k=>k.w>=48&&k.h>=48&&k.label),JSON.stringify(r.keys));
    assert.ok(r.contrast>=7,'contrast '+r.contrast);
    assert.ok(r.centre<=2,'centre '+r.centre);
    assert.ok(Math.abs(r.bottom)<=1,'bottom '+r.bottom);
    assert.equal(samples.filter(x=>x.overlap).length,0,'HUD over the switcher');
    console.log(engine,w+'×'+h,'⌥ Tab →',r.keys.map(k=>k.label+' '+k.w+'×'+k.h).join(', '),'· contraste '+r.contrast.toFixed(1)+':1 · centrado ±'+r.centre.toFixed(1)+' · 20 px sobre la barra · sin solape con el selector');
    await press(p.locator('#tour-close'));
  }
  // The visitor's own ⌥Tab with the stage focused shows the HUD with ⌥ pressed.
  await p.setViewportSize({width:1440,height:900});await gotoHome(p,url);
  await p.locator('[data-scene=hero]').focus();
  await p.keyboard.down('Alt');await p.keyboard.press('Tab');
  const mirror=await p.evaluate(()=>({visible:!document.querySelector('.key-hud').hidden,option:document.querySelector('.key-hud [data-key=option]').hasAttribute('data-down'),switcher:!displays.hero.switcher.hidden}));
  await p.keyboard.up('Alt');
  assert.deepEqual(mirror,{visible:true,option:true,switcher:true});
  assert.deepEqual(errors,[]);
  console.log(engine+' → ⌥Tab real con el escenario enfocado: teclas visibles con ⌥ pulsada');
 }finally{await browser.close();}
})().catch(e=>{console.error(e);process.exitCode=1});
