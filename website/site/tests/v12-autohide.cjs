// brief-v12 §1: "Hide bar automatically" never hides the bar; it opens a callout above the invoke point.
const assert=require('node:assert/strict');const {launch,watch,run,gotoHome}=require('./_v12lib.cjs');
const [url,engine]=process.argv.slice(2);
const copy=require('../src/i18n/'+new URL(url).pathname.split('/')[1]+'.json');
run(async()=>{const b=await launch(engine);try{
  const p=await b.newPage({locale:'en-US',viewport:{width:1440,height:900}});const errors=watch(p);
  await gotoHome(p,url);
  for(const scene of ['hero','taskbar','switcher','zones','themes']){
    await p.evaluate(s=>{void displays[s];const r=document.querySelector(`[data-scene=${s}]`);scrollTo({top:r.getBoundingClientRect().top+scrollY-120,behavior:'instant'});},scene);
    await p.waitForTimeout(150);
    const bar=p.locator(`[data-scene=${scene}] .native-bar`);
    const before=await bar.boundingBox();
    const spot=await p.evaluate(s=>{const r=displays[s].nativeBar.querySelector('.bar-spacer').getBoundingClientRect();return {x:r.left+Math.min(r.width/2,60),y:r.top+r.height/2};},scene);
    await p.mouse.click(spot.x,spot.y,{button:'right'});
    const item=p.locator(`[data-scene=${scene}] .native-menu [data-menu-index="0"]`);
    assert.equal((await item.innerText()).trim(),copy['native.autoHide']);
    await item.click();const at=Date.now();
    await p.waitForFunction(s=>{const c=displays[s].callout.node;return !c.hidden&&c.dataset.kind==='message';},scene,{timeout:200});
    const c=await p.evaluate(s=>{const n=displays[s].callout.node,t=n.querySelector('.callout-tail').getBoundingClientRect();return {title:n.querySelector('strong').textContent,tail:t.left+t.width/2};},scene);
    assert.equal(c.title,copy['v12.autoHideTitle']);
    assert.ok(Math.abs(c.tail-spot.x)<=2,scene+' tail '+c.tail+' vs '+spot.x);
    await p.waitForTimeout(Math.max(0,2000-(Date.now()-at)));
    assert.deepEqual(await bar.boundingBox(),before,scene+' bar moved');
    assert.ok(await bar.isVisible());
    assert.equal(await p.evaluate(()=>document.querySelectorAll('[data-autohide],[data-bar-hidden]').length),0);
  }
  assert.deepEqual(errors,[]);
  console.log(engine+' → «Hide bar automatically» abre el aviso en 5 escenas; la barra sigue igual y visible a 2 s');
}finally{await b.close();}});
