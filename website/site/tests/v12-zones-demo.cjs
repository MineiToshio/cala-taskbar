// v12 fix round #8: the Zones "Show demo" never throws when the layout strip has no visible target
// (it crashed with "null.x" in dragTo); it skips that leg, still snaps Documents and finishes. Desktop and phone.
const assert=require('node:assert/strict');const {launch,watch,run,gotoHome}=require('./_v12lib.cjs');
const [url,engine]=process.argv.slice(2);
run(async()=>{const b=await launch(engine);try{
  const p=await b.newPage({locale:'en-US',viewport:{width:1440,height:900}});const errors=watch(p);
  for(const [w,h,hide] of [[1440,900,true],[375,667,false],[375,667,true]]){
    await p.setViewportSize({width:w,height:h});await gotoHome(p,url);
    if(hide)await p.addStyleTag({content:'[data-scene=zones] .zone-picker{display:none!important}'});
    await p.evaluate(()=>document.getElementById('feature-zones').scrollIntoView({block:'start'}));await p.waitForTimeout(400);
    await p.locator('[data-demo=zones]').click();
    await p.waitForFunction(()=>/Stop|Detener/.test(document.querySelector('[data-demo=zones]').textContent),null,{timeout:5000});
    // The demo restores the desktop when it ends, so the snap is observed while it runs.
    const snapped=await p.waitForFunction(()=>Boolean(displays.zones.windows.find(x=>x.id==='files').snapFrame),null,{timeout:40000,polling:100}).then(()=>true,()=>false);
    await p.waitForFunction(()=>!/Stop|Detener/.test(document.querySelector('[data-demo=zones]').textContent),null,{timeout:40000,polling:200});
    assert.deepEqual(errors,[],w+' errors');
    assert.equal(snapped,true,w+' Documents snapped');
    console.log(engine,w+'×'+h,hide?'sin franja visible':'franja normal','→ la demostración termina sin errores y encaja Documentos');
  }
}finally{await b.close();}});
