// brief-v12 §8: "Set up Cala your way" — the Taskbar style and previews card drives a live stage.
const assert=require('node:assert/strict');const {launch,watch,run,gotoHome}=require('./_v12lib.cjs');
const [url,engine]=process.argv.slice(2);
run(async()=>{const b=await launch(engine);try{
  const p=await b.newPage({locale:'en-US',viewport:{width:1440,height:900}});const errors=watch(p);
  await gotoHome(p,url+'#setup');await p.waitForTimeout(900);
  await p.evaluate(()=>document.querySelector('#setup .setup-stage').scrollIntoView({block:'center'}));await p.waitForTimeout(300);
  const slide=(id,value)=>p.evaluate(([id,value])=>{const i=document.querySelector('#'+id);i.value=value;i.dispatchEvent(new Event('input',{bubbles:true}));},[id,value]);
  const stage=()=>p.evaluate(()=>{const s=displays.themes,bar=s.nativeBar.getBoundingClientRect(),img=s.nativeBar.querySelector('.bar-app img,.bar-app .app-image,.bar-app svg').getBoundingClientRect();
    return {bar:bar.height,icon:img.width,order:[...s.nativeBar.querySelectorAll('.bar-app')].map(n=>n.dataset.app),theme:document.querySelector('.theme-picker input:checked')?.value,
      icon28:document.querySelector('#setup-icon').value,width:document.querySelector('#setup-width').value,delay:document.querySelector('#setup-delay').value,transparency:document.querySelector('#replica-transparency').value};});
  const defaults=await stage();
  assert.deepEqual([defaults.icon28,defaults.width,defaults.delay,defaults.transparency],['28','420','50','0']);
  // Icon size 36 → bar 56, icons 36.
  await slide('setup-icon',36);await p.waitForTimeout(350);
  let s=await stage();const iconBar=s.bar;assert.ok(Math.abs(s.bar-56)<=1,'bar '+s.bar);assert.ok(Math.abs(s.icon-36)<=1,'icon '+s.icon);
  // Preview width 300 → thumbnail 300 × s.
  await slide('setup-width',300);
  const safari=p.locator('[data-scene=themes] .bar-app[data-app=browser]');
  await safari.hover();await p.waitForTimeout(300);
  const thumb=await p.evaluate(()=>({w:displays.themes.previewPanel.querySelector('.window-thumb').getBoundingClientRect().width,s:displays.themes.depictScale()}));
  assert.ok(Math.abs(thumb.w-300*thumb.s)<=2,`thumb ${thumb.w} vs ${300*thumb.s}`);
  // Fix round #6: the "Drag icons" prompt steps aside while the preview is open, and comes back after.
  const prompt=()=>p.evaluate(()=>{const c=displays.themes.callout.node;return !c.hidden&&c.dataset.kind==='prompt';});
  assert.equal(await prompt(),false,'prompt hidden over the preview');
  await p.mouse.move(5,5);await p.waitForTimeout(500);
  assert.equal(await prompt(),true,'prompt back after the preview');
  // Preview delay 600 → hidden at 500 ms, shown at 650. The hover starts both samples on page timers:
  // a round trip from the test can land after 600 ms and then says nothing about the delay.
  await slide('setup-delay',600);
  await safari.evaluate(icon=>{window.previewHidden=[];icon.addEventListener('pointerover',()=>{
    for(const ms of [500,650])setTimeout(()=>window.previewHidden.push(displays.themes.previewPanel.hidden),ms);
  },{once:true});});
  await safari.hover();
  await p.waitForFunction(()=>window.previewHidden.length===2);
  const [at500,at650]=await p.evaluate(()=>window.previewHidden);
  assert.equal(at500,true,'preview before 600 ms');assert.equal(at650,false,'preview at 650 ms');
  await p.mouse.move(5,5);await p.waitForTimeout(500);
  // Transparency 40 % → background alpha .6, icons opaque.
  // The System theme paints a translucent material, so the bar's alpha is compared with its own value at 0 %.
  const alpha=()=>p.evaluate(()=>{const s=displays.themes,c=getComputedStyle(s.nativeBar).backgroundColor,m=c.match(/[\d.]+/g).map(Number);return {alpha:m.length>3?m[3]:1,icons:[...s.nativeBar.querySelectorAll('.bar-app')].every(n=>getComputedStyle(n).opacity==='1')};});
  const opaque=await alpha();
  await slide('replica-transparency',40);
  const glass=await alpha();glass.alpha=+(glass.alpha/opaque.alpha).toFixed(3);
  assert.ok(Math.abs(glass.alpha-.6)<=.02,'alpha '+glass.alpha);assert.ok(glass.icons);
  // Center alignment.
  await p.locator('#setup [data-align=center]').click();
  const mid=await p.evaluate(()=>{const s=displays.themes,l=s.nativeBar.querySelector('.bar-leading').getBoundingClientRect(),bar=s.nativeBar.getBoundingClientRect();return {apps:l.left+l.width/2,stage:bar.left+bar.width/2};});
  assert.ok(Math.abs(mid.apps-mid.stage)<=2,`apps centre ${mid.apps} vs ${mid.stage}`);
  // Drag Notes before Finder.
  const before=(await stage()).order;
  const from=await p.locator('[data-scene=themes] .bar-app[data-app=notes]').boundingBox(),to=await p.locator(`[data-scene=themes] .bar-app[data-app=${before[0]}]`).boundingBox();
  await p.mouse.move(from.x+from.width/2,from.y+from.height/2);await p.mouse.down();
  for(let i=1;i<=20;i++){await p.mouse.move(from.x+from.width/2+(to.x+to.width*.3-from.x-from.width/2)*i/20,from.y+from.height/2);await p.waitForTimeout(40);}
  await p.waitForTimeout(250);await p.mouse.move(to.x+to.width*.3-1,from.y+from.height/2);
  await p.mouse.up();await p.waitForTimeout(350);
  const after=(await stage()).order;assert.notDeepEqual(after,before);assert.ok(after.indexOf('notes')<after.indexOf(before[0]),'notes moved before '+before[0]+': '+before+' → '+after);
  // Reset → Cancel changes nothing; Reset → confirm restores 28 / 420 / 50 / 0 % / System.
  await p.locator('#setup-theme').click();await p.locator('#setup-theme-popover .theme-picker input[value=ocean]').check({force:true});await p.keyboard.press('Escape');assert.equal(await p.locator('#setup-theme-popover').isHidden(),true);
  const changed=await stage();
  await p.locator('#setup-reset').click();await p.locator('#setup-reset-dialog button[value=cancel]').click();await p.waitForTimeout(100);
  assert.deepEqual(await stage(),changed);
  await p.locator('#setup-reset').click();await p.locator('#setup-reset-dialog button[value=reset]').click();await p.waitForTimeout(350);
  s=await stage();
  assert.deepEqual([s.icon28,s.width,s.delay,s.transparency,s.theme],['28','420','50','0','system']);
  assert.ok(Math.abs(s.bar-48)<=1,'bar back to 48: '+s.bar);
  assert.deepEqual(errors,[]);
  console.log(engine,'→ icono 36 → barra',Math.round(iconBar),'· vista previa 300 →',Math.round(thumb.w),'px (s',thumb.s.toFixed(3)+') · retraso 600 · transparencia 40 % → alfa',glass.alpha,'· centrado · Notas antes de',before[0],'· restablecer cancelar/confirmar');
}finally{await b.close();}});
