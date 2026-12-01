const assert=require('node:assert/strict');
const {chromium}=require(process.env.CALA_PLAYWRIGHT_MODULE);
const url=process.argv[2];
(async()=>{
  const b=await chromium.launch({args:JSON.parse(process.env.CALA_CHROMIUM_ARGS)});
  try{
    const p=await b.newPage({locale:"en-US",viewport:{width:1440,height:900}});
    await p.addInitScript(()=>{
      window.cls=0;
      if(PerformanceObserver.supportedEntryTypes.includes('layout-shift')){
        new PerformanceObserver(list=>{
          for(const shift of list.getEntries())if(!shift.hadRecentInput)cls+=shift.value;
        }).observe({type:'layout-shift',buffered:true});
      }
    });
    for(const width of [1024,1440,1920]){
      await p.setViewportSize({width,height:900});
      await p.goto(url+'?depth='+width);
      for(const name of ['taskbar','switcher','zones','tray']){
        const stage=p.locator('[data-scene='+name+']');
        await stage.evaluate(el=>el.scrollIntoView({block:'center',behavior:'instant'}));
        await stage.locator('.native-bar').waitFor();
        const hit=await stage.evaluate(el=>{
          const points=[...el.querySelectorAll('.native-bar button:not([hidden]),.more-grid button:not([hidden]),.switch-card')];
          return points.flatMap(node=>{
            const r=node.getBoundingClientRect();
            if(!r.width || !r.height)return [];
            const hit=document.elementFromPoint(r.x+r.width/2,r.y+r.height/2);
            if(!hit || node.contains(hit) || hit.closest('.flyout,.switcher'))return [];
            return [node.dataset.face||node.dataset.app||node.className];
          });
        });
        assert.deepEqual(hit,[],name+' at '+width);
      }
      await p.evaluate(()=>window.scrollTo({top:document.documentElement.scrollHeight,behavior:'smooth'}));
      await p.waitForTimeout(800);
      assert.ok(await p.evaluate(()=>cls < .02),String(await p.evaluate(()=>cls)));
      console.log(width+' px → centros accesibles y CLS '+(await p.evaluate(()=>cls.toFixed(4))));
    }
  }finally{await b.close();}
})().catch(e=>{console.error(e);process.exitCode=1});
