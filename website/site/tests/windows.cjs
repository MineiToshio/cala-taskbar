const {gotoHome}=require('./_v12lib.cjs');
const assert=require('node:assert/strict');
const {chromium,webkit}=require(process.env.CALA_PLAYWRIGHT_MODULE);
const path=require('node:path'),fs=require('node:fs');
const [url,engine,shots]=process.argv.slice(2);
const copy=require('../src/i18n/'+new URL(url).pathname.split('/')[1]+'.json');
(async()=>{
const browser=engine==='webkit'?await webkit.launch({executablePath:process.env.CALA_WEBKIT}):await chromium.launch({args:JSON.parse(process.env.CALA_CHROMIUM_ARGS)});
try{
 const page=await browser.newPage({locale:"en-US",viewport:{width:1440,height:900},reducedMotion:'reduce',hasTouch:true});
 const errors=[];
 page.on('pageerror',err=>errors.push(err.message));
 page.on('console',m=>{if(m.type()==='error')errors.push(m.text())});
 const hero=page.locator('[data-scene=hero]');
 const bar=id=>hero.locator('.bar-app[data-app='+id+']');
 const win=id=>hero.locator('.desktop-windows [data-window='+id+']');
 const frame=id=>win(id).boundingBox();
 const front=()=>page.evaluate(()=>displays.hero.front);
 const reset=async()=>{await gotoHome(page,url);await bar('files').waitFor();};
 const capture=async (w,name)=>{
   if(!shots)return;
   const dir=path.join(shots,String(w));fs.mkdirSync(dir,{recursive:true});
   await page.screenshot({path:path.join(dir,engine+'-'+name+'.png')});
 };
 const hit=async node=>{
   assert.ok(await node.evaluate(el=>{const r=el.getBoundingClientRect();return el.contains(document.elementFromPoint(r.x+r.width/2,r.y+r.height/2))}));
 };
 await reset(); await capture(1440,'FB2-before');
 assert.equal(await front(),'studio'); await hit(bar('files'));
 const before=await frame('files');
 await bar('files').click(); assert.equal(await front(),'files'); await hit(win('files'));
 assert.equal(await bar('files').evaluate(el=>document.activeElement===el&&el.hasAttribute('data-active')),true);
 await capture(1440,'FB2-after');
 await bar('files').click(); assert.ok(await win('files').isHidden()); assert.equal(await front(),'studio');
 await bar('files').click(); assert.deepEqual(await frame('files'),before);
 await capture(1440,'FB3-restored');
 await page.emulateMedia({reducedMotion:'no-preference'});
 await bar('mailApp').click(); assert.ok(await bar('mailApp').locator('.launch-ghost').isVisible());
 await win('mail-window').waitFor(); assert.equal(await front(),'mail-window'); await hit(win('mail-window'));
 await page.emulateMedia({reducedMotion:'reduce'});
 await bar('previewApp').click(); assert.equal(await front(),'preview-window'); await hit(win('preview-window'));
 await reset(); await bar('browser').hover(); await page.waitForTimeout(620); assert.ok(await hero.locator('.preview-panel').isVisible()); // v11: hero previews on hover
 await page.mouse.move(5,5); await page.waitForTimeout(400); assert.ok(await hero.locator('.preview-panel').isHidden());
 await page.locator('#language').focus(); await page.keyboard.press('Alt+Tab');assert.ok(await hero.locator('.switcher').isHidden());
 await bar('files').click();
 const title=win('files').locator('.sample-title');await hit(title);
 const p=await title.boundingBox();
 await page.mouse.move(p.x+p.width*.55,p.y+14);await page.mouse.down();await page.mouse.move(p.x+p.width*.55-200,p.y+94,{steps:6});await page.mouse.up();
 const region=await page.evaluate(()=>({left:displays.hero.region().left,top:displays.hero.region().top}));
 const moved=await frame('files');assert.ok(Math.abs(moved.x-region.left)<1 && Math.abs(moved.y-before.y-80)<1);
 await capture(1440,'FB5-after-drag');
 const zoom=win('files').locator('[data-window-action=maximize]');
 await hit(zoom); await zoom.click();
 assert.equal(await zoom.getAttribute('aria-pressed'),'true');
 await page.setViewportSize({width:1280,height:720});
 // v11 screen at 1280×720: 24–1256 × 332–672 (1232 × 340).
 await page.waitForFunction(()=>Math.abs(displays.hero.windowNodes.get('files').getBoundingClientRect().width-1232)<1);
 assert.ok(Math.abs((await frame('files')).width-1232)<1);
 await zoom.click(); assert.ok(Math.abs((await frame('files')).x-24)<1);
 await title.dblclick(); assert.equal(await zoom.getAttribute('aria-pressed'),'true');
 await title.dblclick(); assert.equal(await zoom.getAttribute('aria-pressed'),'false');
 const yellow=win('files').locator('[data-window-action=minimize]');await hit(yellow);await yellow.click();
 assert.ok(await win('files').isHidden()); assert.equal(await bar('files').evaluate(el=>document.activeElement===el),true);
 await bar('files').press('Enter'); assert.equal(await front(),'files');
 const red=win('files').locator('[data-window-action=close]');await hit(red);await red.click();assert.ok(await win('files').isHidden());
 assert.ok(await bar('files').evaluate(el=>el.hasAttribute('data-no-windows')&&document.activeElement===el));
 await page.setViewportSize({width:1440,height:900});await reset();
 const desktop=hero.locator('.desktop-edge');await hit(desktop); await desktop.click(); assert.equal(await front(),undefined);
 await bar('mailApp').click();assert.equal(await front(),'mail-window'); await desktop.click();assert.equal(await front(),undefined);
 await desktop.click();assert.equal(await front(),'studio');assert.ok(await win('files').isVisible());
 const start=hero.locator('.bar-start');await hit(start);await start.click();assert.ok((await hero.locator('.cala-callout').innerText()).includes(copy['v11.startTitle']));
 assert.equal(await hero.locator('.cala-callout').isVisible(),true);
 await hero.locator('[data-face=calendar]').click();assert.ok(await hero.locator('.flyout[data-panel=calendar]').isVisible());
 await page.setViewportSize({width:375,height:667});await reset();await bar('files').tap(); assert.equal(await front(),'files'); // v12: a tap applies the click model; long-press previews await hit(win('files'));
 await capture(375,'FB3-touch');
 assert.deepEqual(errors,[]);
 console.log(engine+' → Finder clic/tap/Enter, minimizar y restaurar mismo marco, lanzamiento Mail, reapertura Vista Previa, arrastre y zoom, foco tras cerrar, franja, Inicio, Calendario, vista previa al pasar y toque simple');
}finally{await browser.close()}
})().catch(e=>{console.error(e);process.exitCode=1});
