const {gotoHome}=require('./_v12lib.cjs');
const assert=require('node:assert/strict'),fs=require('node:fs');
const {chromium}=require(process.env.CALA_PLAYWRIGHT_MODULE);
const [url,out]=process.argv.slice(2);
(async()=>{
 const b=await chromium.launch({args:JSON.parse(process.env.CALA_CHROMIUM_ARGS)});
 try{
  const p=await b.newPage({locale:"en-US",viewport:{width:1440,height:900},reducedMotion:'reduce'});
  const pending=new Set(), failed=[];
  p.on('request',request=>pending.add(request));
  p.on('requestfinished',request=>pending.delete(request));
  p.on('requestfailed',request=>{pending.delete(request);failed.push(request.url());});
  const cdp=await p.context().newCDPSession(p);
  await cdp.send('Emulation.setCPUThrottlingRate',{rate:4});
  await gotoHome(p,url);
  await p.locator('[data-scene=hero] .bar-app[data-app=files]').click();
  // With intercepted requests, wait for the export's assets directly before sampling steady-state dragging.
  // baseline.cjs separately measures the first interaction from a cold load.
  await p.evaluate(async()=>{
    await document.fonts.ready;
    await Promise.all([...document.querySelectorAll('[data-scene=hero] img')].map(img=>img.decode()));
  });
  const deadline=Date.now()+30000;
  while(pending.size && Date.now()<deadline)await p.waitForTimeout(20);
  assert.deepEqual([...pending].map(request=>request.url()),[],'export still loading');
  assert.deepEqual(failed,[],'export asset requests failed');
  const title=p.locator('[data-scene=hero] [data-window=files] .sample-title');
  const r=await title.boundingBox();
  const x=r.x+r.width*.55,y=r.y+r.height/2;
  await p.mouse.move(x,y);
  await p.evaluate(()=>{
    window.dragSamples={frames:[],tasks:[]};window.sampleDrag=true;
    let last=performance.now();
    function observe(now){if(window.sampleDrag){dragSamples.frames.push(now-last);last=now;requestAnimationFrame(observe);}}
    requestAnimationFrame(observe);
    window.dragObserver=new PerformanceObserver(list=>dragSamples.tasks.push(...list.getEntries().map(task=>task.duration)));
    dragObserver.observe({type:'longtask'});
  });
  await p.mouse.down();
  for(let i=1;i<=40;i++)await p.mouse.move(x+i*3,y+i*2);
  await p.mouse.up();
  await p.waitForTimeout(32);
  const samples=await p.evaluate(()=>{window.sampleDrag=false;dragObserver.disconnect();return dragSamples;});
  const sorted=samples.frames.slice(1).sort((a,b)=>a-b);
  const p95=sorted[Math.ceil(sorted.length*.95)-1];
  const result={samples,p95,longTasks:samples.tasks.filter(x=>x>50).length};
  fs.writeFileSync(out,JSON.stringify(result,null,2));
  assert.ok(p95<=20,'p95 '+p95);
  assert.equal(result.longTasks,0);
  console.log('Arrastre con CPU 4× → p95 '+p95.toFixed(1)+' ms, '+result.longTasks+' tareas > 50 ms');
 }finally{await b.close();}
})().catch(e=>{console.error(e);process.exitCode=1});
