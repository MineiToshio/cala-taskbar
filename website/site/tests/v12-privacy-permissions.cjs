// brief-v12 §9: short Permissions and Privacy sections that reveal the rest on demand.
const assert=require('node:assert/strict');const {launch,watch,run,gotoHome}=require('./_v12lib.cjs');
const [url,engine]=process.argv.slice(2);
// Visible words at rest, without headings.
const words=sel=>{const root=document.querySelector(sel);const clone=root.cloneNode(true);
  let text=root.innerText;for(const h of root.querySelectorAll('h2,h3'))text=text.replace(h.innerText,'');
  return text.split(/\s+/).filter(w=>/[\p{L}\p{N}]/u.test(w)).length;};
run(async()=>{const b=await launch(engine);try{
  const p=await b.newPage({locale:'en-US',viewport:{width:1440,height:900}});const errors=watch(p);
  for(const lang of ['en','es']){
    await gotoHome(p,new URL('/'+lang+'/',url).href+'#permissions');await p.locator('#language').selectOption(lang);await p.waitForTimeout(200);
    const count=await p.evaluate(`[(${words})('#permissions'),(${words})('#privacy')]`);
    assert.ok(count[0]<=70,lang+' permissions '+count[0]);assert.ok(count[1]<=90,lang+' privacy '+count[1]);
    console.log(engine,lang,'palabras visibles: Permisos',count[0],'(máx 70) · Privacidad',count[1],'(máx 90)');
  }
  // The route wins over the browser language and any saved website preference.
  const copy={en:require('../src/i18n/en.json'),es:require('../src/i18n/es.json')};
  for(const initial of ['en','es']){
    const route=new URL('/'+initial+'/?initial=1#permissions',url);
    const other=initial==='es'?'en':'es';
    await p.evaluate(lang=>localStorage.setItem('cala-website-language',lang),other);
    await gotoHome(p,route.href);
    await p.locator('.perm-picker [data-perm]').first().waitFor();
    assert.equal(await p.locator('#perm-sentence').textContent(),copy[initial].accessPurpose,initial+' sentence from route at load');
    await p.locator('#language').selectOption(other);
    assert.equal(await p.locator('#perm-sentence').textContent(),copy[other].accessPurpose,initial+' sentence after switching');
    await p.locator('#language').selectOption(initial);
    assert.equal(await p.locator('#perm-sentence').textContent(),copy[initial].accessPurpose,initial+' sentence after switching back');
  }
  await p.locator('#language').selectOption('en');
  // Each chip selects its card; With / Without changes the demo's DOM; the disclosure expands.
  const chips=await p.evaluate(()=>[...document.querySelectorAll('.perm-picker [data-perm]')].map(c=>c.dataset.perm));
  assert.equal(chips.length,7);
  const sentences=new Set();
  for(const id of chips){
    await p.locator(`.perm-picker [data-perm=${id}]`).click();
    assert.equal(await p.locator(`.perm-picker [data-perm=${id}]`).getAttribute('aria-selected'),'true');
    sentences.add(await p.locator('#perm-sentence').textContent());
    const withDom=await p.locator('#perm-demo').innerHTML();
    await p.locator('[data-perm-state=without]').click();
    const withoutDom=await p.locator('#perm-demo').innerHTML();
    assert.notEqual(withoutDom,withDom,id+' without');
    if(id==='record')assert.ok(/<img|window-thumb|sample-/.test(withDom)&&!/window-thumb/.test(withoutDom),'record: thumbnail vs app icon');
    await p.locator('[data-perm-state=with]').click();
  }
  assert.equal(sentences.size,7);
  const disclosure=p.locator('.perm-disclosure');
  await disclosure.click();assert.equal(await disclosure.getAttribute('aria-expanded'),'true');assert.ok(await p.locator('#perm-asks').isVisible());
  await disclosure.click();assert.equal(await disclosure.getAttribute('aria-expanded'),'false');
  // Privacy rows expand and collapse.
  const rows=p.locator('.privacy-row > button');assert.equal(await rows.count(),4);
  for(let i=0;i<4;i++){
    const row=rows.nth(i),target=p.locator('#'+await row.getAttribute('aria-controls'));
    await row.click();assert.equal(await row.getAttribute('aria-expanded'),'true');assert.ok(await target.isVisible());assert.ok((await target.textContent()).trim().length>10);
    await row.click();assert.equal(await row.getAttribute('aria-expanded'),'false');assert.ok(await target.isHidden());
  }
  // Phones: each section ≤ 900 tall at rest, no horizontal overflow.
  await p.setViewportSize({width:390,height:844});await gotoHome(p,url+'#permissions');await p.waitForTimeout(300);
  const phone=await p.evaluate(()=>({perm:document.querySelector('#permissions').getBoundingClientRect().height,priv:document.querySelector('#privacy').getBoundingClientRect().height,sw:document.documentElement.scrollWidth,iw:innerWidth}));
  assert.ok(phone.perm<=900,'permissions '+phone.perm);assert.ok(phone.priv<=900,'privacy '+phone.priv);assert.equal(phone.sw,phone.iw);
  assert.deepEqual(errors,[]);
  console.log(engine,'→ 7 permisos con Con/Sin y detalle; 4 filas de privacidad; a 390: Permisos',Math.round(phone.perm),'px, Privacidad',Math.round(phone.priv),'px');
}finally{await b.close();}});
