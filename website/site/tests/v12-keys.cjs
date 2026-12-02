// brief-v12 §5: the Option + Tab chapter keeps its keycaps inside the stage, reachable after navigating to #feature-switcher.
const assert=require('node:assert/strict');const {launch,watch,run,gotoHome}=require('./_v12lib.cjs');
const [url,engine]=process.argv.slice(2);
run(async()=>{const b=await launch(engine);try{
  const p=await b.newPage({locale:'en-US'});const errors=watch(p);
  for(const [w,h] of [[1280,720],[1440,900],[390,844],[375,667]]){
    await p.setViewportSize({width:w,height:h});await gotoHome(p,url);
    // Anchor navigation with the smooth scroll; it finishes with the heading 16 px from the top.
    await p.evaluate(()=>{location.hash='#feature-switcher';});
    await p.waitForFunction(()=>{const top=document.querySelector('#feature-switcher h3, #feature-switcher h2').getBoundingClientRect().top;const ok=Math.abs(top-16)<=1.5;const last=window.__last;window.__last=top;return ok&&last===top;},null,{timeout:5000,polling:100});
    const keys=await p.evaluate(()=>[...document.querySelectorAll('#feature-switcher .switch-keys .cala-key')].map(k=>{const q=k.getBoundingClientRect(),e=document.elementFromPoint(q.x+q.width/2,q.y+q.height/2);return {key:k.dataset.keycap,top:q.top,bottom:q.bottom,w:q.width,h:q.height,hit:k.contains(e)};}));
    for(const k of keys.filter(k=>k.key==='option'||k.key==='tab')){
      assert.ok(k.top>=0&&k.bottom<=h,`${w}×${h} ${k.key} ${k.top}–${k.bottom}`);
      assert.ok(k.w>=48&&k.h>=48,`${w}×${h} ${k.key} ${k.w}×${k.h}`);
      assert.ok(k.hit,`${w}×${h} ${k.key} hit-test`);
    }
    assert.equal(keys.filter(k=>k.key==='option'||k.key==='tab').length,2);
    // Tab ×2, then ⌥: the front window changed.
    const before=await p.evaluate(()=>displays.switcher.front);
    const tab=p.locator('#feature-switcher .switch-keys [data-keycap=tab]'),opt=p.locator('#feature-switcher .switch-keys [data-keycap=option]');
    await tab.click();await p.waitForTimeout(150);await tab.click();await p.waitForTimeout(150);await opt.click();await p.waitForTimeout(300);
    const after=await p.evaluate(()=>({front:displays.switcher.front,open:!displays.switcher.switcher.hidden}));
    assert.notEqual(after.front,before);assert.equal(after.open,false);
    console.log(engine,w+'×'+h,'teclas ⌥ y Tab dentro de la vista,',keys.map(k=>k.key+' '+Math.round(k.w)+'×'+Math.round(k.h)+' @'+Math.round(k.top)).join(', '),'· frente',before,'→',after.front);
  }
  assert.deepEqual(errors,[]);
}finally{await b.close();}});
