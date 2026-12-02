// brief-v12 §3 and §10: playful Cala content (no old samples, ≤ 60 words per window) and the 1.5.4 app menus.
const assert=require('node:assert/strict'),fs=require('node:fs'),path=require('node:path');const {launch,watch,run,gotoHome}=require('./_v12lib.cjs');
const [url,engine]=process.argv.slice(2);
const en=JSON.parse(fs.readFileSync(path.join(__dirname,'..','src','i18n','en.json'),'utf8')),es=JSON.parse(fs.readFileSync(path.join(__dirname,'..','src','i18n','es.json'),'utf8'));
const inventory=fs.readFileSync(path.join(__dirname,'..','..','design','INVENTORY-v8.md'),'utf8');
const contentKeys=Object.keys(en).filter(k=>k.startsWith('v12.content.'));
assert.ok(contentKeys.length>=30);
for(const k of contentKeys){assert.ok(es[k],'ES missing '+k);assert.ok(inventory.includes('`'+k+'`'),'INVENTORY missing '+k);}
const obsolete=['Studio Journal','Component Library','Monthly budget','Design review agenda'];
run(async()=>{const b=await launch(engine);try{
  const p=await b.newPage({locale:'en-US',viewport:{width:1440,height:900},reducedMotion:'reduce'});const errors=watch(p);
  for(const lang of ['en','es']){
    await gotoHome(p,new URL('/'+lang+'/',url).href);await p.locator('#language').selectOption(lang);
    const sample=await p.evaluate(()=>Object.values(strings).flatMap(dict=>Object.values(dict)).join('\n')+'\n'+document.body.textContent);
    for(const old of obsolete)assert.ok(!sample.includes(old),old+' still in the page');
    const words=await p.evaluate(()=>{const s=displays.hero;for(const w of s.windows){w.closed=false;w.minimized=false;}s.renderWindows();
      return [...s.windowNodes.values()].map(n=>[n.dataset.window,n.innerText.split(/\s+/).filter(w=>/[\p{L}\p{N}]/u.test(w)).length]);});
    for(const [id,count] of words)assert.ok(count<=60,lang+' '+id+' '+count+' words');
    console.log(engine,lang,'palabras por ventana:',words.map(([id,c])=>id+' '+c).join(', '));
  }
  // Fix round #11: with a mouse the Widgets line says "Click"; ES uses «Haz clic».
  assert.match(await p.locator('#widgets-intro').textContent(),/Haz clic en uno para probarlo/);
  // Fix round #13: the Spanish Safari page has a native title.
  assert.ok((await p.evaluate(()=>document.querySelector('[data-scene=hero] [data-window=studio]').innerText)).includes('Rincones de trabajo'));
  // Fix round #10: the bar clock and the Calendar panel use one time format (both 12 h or both 24 h).
  const clocks=await p.evaluate(()=>{const s=displays.hero;s.openPanel('calendar');const bar=s.nativeBar.querySelector('[data-clock]').textContent,
    range=(s.flyout.innerText.match(/\d{1,2}:\d{2}[^\n]*–[^\n]*/)||[''])[0],big=s.flyout.querySelector('[data-clock-seconds]')?.textContent||'';
    s.closePanel();return {bar,range,big};});
  const twelve=t=>/[ap]\.?\s?m\.?|AM|PM/i.test(t);
  assert.ok(clocks.range&&clocks.big,'calendar times '+JSON.stringify(clocks));
  assert.equal(twelve(clocks.bar),twelve(clocks.range),'bar '+clocks.bar+' vs agenda '+clocks.range);
  assert.equal(twelve(clocks.bar),twelve(clocks.big),'bar '+clocks.bar+' vs panel clock '+clocks.big);
  // Fix round #7: Notes' title bar is visible and its checklist shows only whole lines, at every desktop size.
  for(const [w,h] of [[1024,768],[1280,720],[1440,900],[1920,1080]]){
    await p.setViewportSize({width:w,height:h});await gotoHome(p,url);
    const notes=await p.evaluate(()=>{const n=displays.hero.windowNodes.get('notes'),t=n.querySelector('.sample-title').getBoundingClientRect(),win=n.getBoundingClientRect();
      const visible=[.1,.5,.9].every(f=>n.contains(document.elementFromPoint(t.left+t.width*f,t.top+t.height/2)));
      const cut=[...n.querySelectorAll('.sample-page li')].filter(l=>!l.hidden).some(l=>l.getBoundingClientRect().bottom>win.bottom-1);
      return {visible,cut};});
    assert.deepEqual(notes,{visible:true,cut:false},w+'×'+h+' Notes');
  }
  await p.setViewportSize({width:1440,height:900});await gotoHome(p,url);
  console.log(engine,'→ reloj de la barra',clocks.bar,'y Calendario',clocks.range,'con el mismo formato; Notas visible y sin líneas cortadas en 1024–1920');
  // App menus (1.5.4): Finder → Recent with 3 items; choosing one shows a callout and launch feedback.
  await p.emulateMedia({reducedMotion:'no-preference'});
  await gotoHome(p,url);await p.locator('#language').selectOption('en');
  await p.locator('[data-scene=hero] .bar-app[data-app=files]').click({button:'right'});
  const menu=p.locator('[data-scene=hero] .native-menu');
  assert.match(await menu.locator('.menu-header').innerText(),/Recent/);
  const recents=await menu.evaluate(m=>{const h=m.querySelector('.menu-header');const items=[];for(let n=h.nextElementSibling;n&&n.matches('button');n=n.nextElementSibling)items.push(n.textContent);return items;});
  assert.equal(recents.length,3);
  await menu.locator('button',{hasText:recents[0]}).click();
  assert.match(await p.locator('[data-scene=hero] .cala-callout').innerText(),new RegExp('Opens '+recents[0]));
  assert.equal(await p.locator('[data-scene=hero] .bar-app[data-app=files] .launch-ghost').count(),1);
  // Safari → Close all windows: both Safari windows are gone and the indicator becomes a dot.
  await p.keyboard.press('Escape');
  await p.locator('[data-scene=hero] .bar-app[data-app=browser]').click({button:'right'});
  await menu.locator('button',{hasText:'Close all windows'}).click();
  const safari=await p.evaluate(()=>({open:displays.hero.windows.filter(w=>w.app==='browser'&&!w.closed).length,dot:displays.hero.nativeBar.querySelector('[data-app=browser]').hasAttribute('data-no-windows')}));
  assert.deepEqual(safari,{open:0,dot:true});
  assert.deepEqual(errors,[]);
  console.log(engine+' → sin muestras antiguas; menú de Finder con 3 recientes, aviso y lanzamiento; Safari → Cerrar todas las ventanas');
}finally{await b.close();}});
