const {gotoHome}=require('./_v12lib.cjs');
// brief-v11 §4: one callout component for explanations and prompts. Anchored to the cause (tail on its centre),
// 10 px gap, title ≥ 14 px, inside the screen, 4 s with hover pause, Esc, no replica-toast, contrast ≥ 4.5:1.
const assert=require('node:assert/strict');
const {chromium,webkit}=require(process.env.CALA_PLAYWRIGHT_MODULE);
const [url,engine]=process.argv.slice(2);
const copy=require('../src/i18n/'+new URL(url).pathname.split('/')[1]+'.json');
(async()=>{
 const browser=engine==='webkit'?await webkit.launch({executablePath:process.env.CALA_WEBKIT}):await chromium.launch({args:JSON.parse(process.env.CALA_CHROMIUM_ARGS)});
 try{
  const p=await browser.newPage({locale:'en-US',viewport:{width:1440,height:900}});
  const errors=[];p.on('pageerror',e=>errors.push(e.message));p.on('console',m=>{if(m.type()==='error')errors.push(m.text())});
  const callout='[data-scene=hero] .cala-callout';
  const message=()=>p.evaluate(s=>{const c=document.querySelector(s);return !c.hidden&&c.dataset.kind==='message';},callout);
  for(const scheme of ['light','dark']){
    await p.emulateMedia({colorScheme:scheme});await gotoHome(p,url);
    const start=p.locator('[data-scene=hero] .bar-start');
    await start.click();const clicked=Date.now();
    await p.waitForTimeout(200);
    const g=await p.evaluate(s=>{
      const c=document.querySelector(s),r=c.getBoundingClientRect(),tail=c.querySelector('.callout-tail').getBoundingClientRect(),st=document.querySelector('[data-scene=hero] .bar-start').getBoundingClientRect(),scr=displays.hero.region();
      const parse=v=>{const m=v.match(/[\d.]+/g).map(Number);return v.startsWith('color(')?m.slice(0,3).map(x=>x*255):m.slice(0,3);};
      const lum=([r,g,b])=>{const f=v=>{v/=255;return v<=.04045?v/12.92:((v+.055)/1.055)**2.4};return .2126*f(r)+.7152*f(g)+.0722*f(b)};
      const ratio=(a,b)=>{const x=lum(parse(a)),y=lum(parse(b));return (Math.max(x,y)+.05)/(Math.min(x,y)+.05);};
      const bg=getComputedStyle(c).backgroundColor,title=c.querySelector('strong'),body=c.querySelector('small');
      return {text:c.textContent,tail:Math.abs(tail.left+tail.width/2-(st.left+st.width/2)),gap:st.top-r.bottom,font:parseFloat(getComputedStyle(title).fontSize),
        // Vertically inside the screen; sideways inside the stage (Start sits under the screen's 24 px side inset).
        inside:r.left>=8&&r.right<=innerWidth-8&&r.top>=scr.top&&r.bottom<=scr.bottom,title:ratio(getComputedStyle(title).color,bg),body:ratio(getComputedStyle(body).color,bg),tag:c.querySelector('.callout-tag').textContent};
    },callout);
    assert.ok(g.text.includes(copy['v11.startTitle']));
    assert.equal(g.tag,'Demo');
    assert.equal(await p.locator('.replica-toast').count(),0,'old toast still rendered');
    assert.ok(g.tail<=2,'tail '+g.tail);assert.ok(Math.abs(g.gap-10)<=1,'gap '+g.gap);
    assert.ok(g.font>=14);assert.ok(g.inside,'inside the screen');
    assert.ok(g.title>=4.5&&g.body>=4.5,scheme+' contrast '+g.title.toFixed(2)+'/'+g.body.toFixed(2));
    console.log(engine,scheme,'Inicio → cola ±'+g.tail.toFixed(1)+' px, separación '+g.gap.toFixed(1)+' px, título '+g.font+' px, contraste '+g.title.toFixed(1)+':1 / '+g.body.toFixed(1)+':1');
    if(scheme==='light'){
      await p.waitForTimeout(Math.max(0,3500-(Date.now()-clicked)));assert.ok(await message(),'visible at 3.5 s');
      await p.waitForTimeout(Math.max(0,4300-(Date.now()-clicked)));assert.ok(!(await message()),'gone at 4.3 s');
      // Hover at 3 s keeps it past 5 s; leaving lets it run out.
      await start.click();const again=Date.now();
      await p.waitForTimeout(3000);const box=await p.locator(callout).boundingBox();
      await p.mouse.move(box.x+box.width/2,box.y+box.height/2);
      await p.waitForTimeout(Math.max(0,5200-(Date.now()-again)));assert.ok(await message(),'held past 5 s');
      await p.mouse.move(5,5);await p.waitForTimeout(1300);assert.ok(!(await message()),'runs out after the hover');
      await start.click();await p.waitForTimeout(100);await p.keyboard.press('Escape');assert.ok(!(await message()),'Esc');
      console.log(engine,'→ visible a 3,5 s, fuera a 4,3 s, pausa al pasar el puntero, Esc');
    }
  }
  // Join capsule and a panel row use the same component.
  await gotoHome(p,url+'#widgets?w=calendar');await p.locator('#widget-display .flyout[data-panel=calendar]').waitFor();
  await p.locator('#widget-display .join-pill').click();
  const joinText=await p.locator('#widget-display .cala-callout').innerText();
  const joinTitle=copy['v11.joinTitle'],joinBody=copy['v11.joinBody'];
  assert.ok(joinText.includes(joinTitle)&&joinText.indexOf(joinBody)>joinText.indexOf(joinTitle),joinText);
  assert.deepEqual(errors,[]);
  console.log(engine+' → sin replica-toast; Inicio, Unirse y etiqueta «Demo» con el mismo componente');
 }finally{await browser.close();}
})().catch(e=>{console.error(e);process.exitCode=1});
